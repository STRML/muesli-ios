import Foundation

/// Persisted snapshot of the user's fast-adapting personal language model.
/// Compact (~15-40 KB JSON capped), strictly on-device, fed by typed words, swiped words, and Muesli voice dictations.
struct TypingPersonalLMData: Codable, Equatable, Sendable {
    struct Unigram: Codable, Equatable, Sendable {
        var count: Int
        var lastTick: Int
    }

    static let maximumUnigrams = 2_000
    static let maximumBigramContexts = 500
    static let maximumFollowersPerContext = 8
    static let maximumTypoPairs = 300

    var tick: Int = 0
    /// Lowercased word -> usage count & recency tick.
    var unigrams: [String: Unigram] = [:]
    /// Lowercased prevWord -> [lowercased nextWord: count].
    var bigrams: [String: [String: Int]] = [:]
    /// Explicitly learned personal typo -> preferred replacement (e.g., from tapping a correction in the strip).
    var typoPairs: [String: String] = [:]
}

@MainActor
protocol TypingPersonalLMStoring: AnyObject {
    func load() -> TypingPersonalLMData
    func save(_ data: TypingPersonalLMData)
}

@MainActor
final class TypingPersonalLMDefaults: TypingPersonalLMStoring {
    static let defaultKey = "muesli.keyboard.personalLM.v1"

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = TypingPersonalLMDefaults.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> TypingPersonalLMData {
        guard let raw = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(TypingPersonalLMData.self, from: raw)
        else { return TypingPersonalLMData() }
        return decoded
    }

    func save(_ data: TypingPersonalLMData) {
        guard let encoded = try? JSONEncoder().encode(data) else { return }
        defaults.set(encoded, forKey: key)
    }
}

/// Fast online personal language model (unigrams + bigrams + personal typo pairs) that learns from every
/// committed typed word, swiped word, strip acceptance, rejection, and Muesli voice dictation.
@MainActor
final class TypingPersonalLM {
    private static let saveBatchInterval = 6

    private(set) var data: TypingPersonalLMData
    private let store: TypingPersonalLMStoring?
    private var unsavedMutations = 0
    private var deleteIndex: [String: [String]] = [:]
    private var indexedWords = Set<String>()

    init(store: TypingPersonalLMStoring? = nil) {
        self.store = store
        self.data = store?.load() ?? TypingPersonalLMData()
        rebuildDeleteIndex()
    }

    // MARK: Recording Signals

    /// Records a committed word (typed, swiped, or corrected) with its preceding word for immediate adaptation.
    func recordCommittedWord(_ word: String, previousWord: String?, weight: Int = 1) {
        let lower = Self.normalizeToken(word)
        guard Self.isLearnableToken(lower) else { return }

        data.tick &+= 1
        var entry = data.unigrams[lower] ?? .init(count: 0, lastTick: data.tick)
        entry.count = min(entry.count + max(1, weight), 50_000)
        entry.lastTick = data.tick
        data.unigrams[lower] = entry
        if entry.count >= 2 {
            indexWordIfNeeded(lower)
        }
        trimUnigramsIfNeeded()

        if let rawPrev = previousWord {
            let prev = Self.normalizeToken(rawPrev)
            if Self.isLearnableToken(prev) {
                var followers = data.bigrams[prev] ?? [:]
                followers[lower] = min((followers[lower] ?? 0) + max(1, weight), 10_000)
                if followers.count > TypingPersonalLMData.maximumFollowersPerContext {
                    let sorted = followers.sorted { ($0.value, $0.key) > ($1.value, $1.key) }
                    followers = Dictionary(uniqueKeysWithValues: sorted.prefix(TypingPersonalLMData.maximumFollowersPerContext).map { ($0.key, $0.value) })
                }
                data.bigrams[prev] = followers
                trimBigramsIfNeeded()
            }
        }
        markDirty()
    }

    /// Feeds committed Muesli voice dictation directly into the personal LM so spoken vocabulary, names,
    /// profanity, and phrases warm up typing autocorrect immediately with zero manual training.
    func ingestDictatedText(_ text: String) {
        let tokens = Self.extractWords(from: text)
        guard !tokens.isEmpty else { return }
        var previous: String?
        for token in tokens {
            // Spoken words are strong deliberate vocabulary signals (weight 2 makes them immediately eligible
            // as correction targets when mistyped on the keyboard).
            recordCommittedWord(token, previousWord: previous, weight: 2)
            previous = token
        }
        flush()
    }

    /// Records an explicit correction chosen by the user (e.g., tapping a suggestion pill).
    func recordAcceptedCorrection(typed: String, chosen: String, previousWord: String?) {
        let lowerTyped = Self.normalizeToken(typed)
        let lowerChosen = Self.normalizeToken(chosen)
        guard Self.isLearnableToken(lowerTyped), Self.isLearnableToken(lowerChosen), lowerTyped != lowerChosen else { return }
        data.typoPairs[lowerTyped] = lowerChosen
        if data.typoPairs.count > TypingPersonalLMData.maximumTypoPairs, let victim = data.typoPairs.keys.first {
            data.typoPairs.removeValue(forKey: victim)
        }
        recordCommittedWord(lowerChosen, previousWord: previousWord, weight: 2)
    }

    /// One-shot protection: rejecting an autocorrect immediately erases any typo pair for `original` and
    /// promotes `original` in the user's personal unigrams.
    func noteRejection(original: String, previousWord: String?) {
        let lower = Self.normalizeToken(original)
        guard !lower.isEmpty else { return }
        data.typoPairs.removeValue(forKey: lower)
        if Self.isLearnableToken(lower) {
            recordCommittedWord(lower, previousWord: previousWord, weight: 2)
        }
        flush()
    }

    func flush() {
        guard unsavedMutations > 0 else { return }
        unsavedMutations = 0
        store?.save(data)
    }

    // MARK: Queries & Scoring

    func unigramCount(of word: String) -> Int {
        data.unigrams[Self.normalizeToken(word)]?.count ?? 0
    }

    func bigramCount(previousWord: String?, word: String) -> Int {
        guard let prev = previousWord.map(Self.normalizeToken), !prev.isEmpty else { return 0 }
        return data.bigrams[prev]?[Self.normalizeToken(word)] ?? 0
    }

    func learnedTypoTarget(for typed: String) -> String? {
        data.typoPairs[Self.normalizeToken(typed)]
    }

    /// Score bonus (`>= 0`, subtracted from candidate score) reflecting personal unigram frequency, recency,
    /// and personal bigram context. Quickly lets the user's real vocabulary outrank generic dictionary guesses.
    func scoreBonus(for candidate: String, previousWord: String?) -> Double {
        let lower = Self.normalizeToken(candidate)
        var bonus = 0.0
        if let entry = data.unigrams[lower], entry.count > 0 {
            // Smooth log ramp: count 1 -> 0.08, count 2 -> 0.16, count 5 -> 0.28, count 20+ -> ~0.48.
            bonus += min(0.50, 0.14 * log2(Double(entry.count) + 1.0))
            // Recency boost for words used in the last ~50 words.
            let age = data.tick &- entry.lastTick
            if age < 50 {
                bonus += 0.06
            }
        }
        let bg = bigramCount(previousWord: previousWord, word: lower)
        if bg > 0 {
            bonus += min(0.42, 0.18 * log2(Double(bg) + 1.0))
        }
        return min(0.82, bonus)
    }

    /// Fast candidate search over the user's personal vocabulary (`count >= 2`, excluding `excluded`) so
    /// mistyping personal names, slang, or domain jargon (`muesil` -> `muesli`) corrects immediately.
    func personalCandidates(for typed: String, excluding excluded: Set<String> = []) -> [String] {
        let lower = Self.normalizeToken(typed)
        guard lower.count >= 3, lower.count <= 24, lower.allSatisfy(\.isLetter) else { return [] }
        var found: [String] = []
        var seen = Set<String>()
        func consider(_ word: String) {
            guard word != lower,
                  !excluded.contains(word),
                  (data.unigrams[word]?.count ?? 0) >= 2,
                  seen.insert(word).inserted
            else { return }
            found.append(word)
        }
        if let direct = data.typoPairs[lower], !excluded.contains(direct) {
            if seen.insert(direct).inserted { found.append(direct) }
        }
        if let exact = deleteIndex[lower] {
            for word in exact { consider(word) }
        }
        let chars = Array(lower)
        for i in 0..<chars.count {
            var copy = chars
            copy.remove(at: i)
            let deleted = String(copy)
            if data.unigrams[deleted] != nil {
                consider(deleted)
            }
            if let matches = deleteIndex[deleted] {
                for word in matches where TypingEditDistance.between(lower, word) <= 2 {
                    consider(word)
                }
            }
        }
        if chars.count >= 3 {
            for i in 0..<(chars.count - 1) where chars[i] != chars[i + 1] {
                var swapped = chars
                swapped.swapAt(i, i + 1)
                let candidate = String(swapped)
                if data.unigrams[candidate] != nil {
                    consider(candidate)
                }
            }
        }
        return found.sorted { (data.unigrams[$0]?.count ?? 0) > (data.unigrams[$1]?.count ?? 0) }
    }

    // MARK: Context Extraction

    /// Extracts the word immediately preceding `typedWord` from `contextBefore`.
    static func previousWord(before typedWord: String, in contextBefore: String?) -> String? {
        guard let contextBefore, !contextBefore.isEmpty else { return nil }
        var prefix = contextBefore
        if !typedWord.isEmpty, prefix.hasSuffix(typedWord) {
            prefix = String(prefix.dropLast(typedWord.count))
        }
        // Trim trailing whitespace only (stop across sentence boundaries like `.`, `!`, `?`, `\n`).
        while let last = prefix.last, last == " " || last == "\t" {
            prefix.removeLast()
        }
        guard let lastChar = prefix.last, lastChar.isLetter || lastChar == "'" || lastChar == "\u{2019}" else {
            return nil
        }
        var end = prefix.endIndex
        var start = end
        while start > prefix.startIndex {
            let prev = prefix.index(before: start)
            let ch = prefix[prev]
            if ch.isLetter || ch == "'" || ch == "\u{2019}" {
                start = prev
            } else {
                break
            }
        }
        let token = String(prefix[start..<end]).replacingOccurrences(of: "\u{2019}", with: "'")
        return token.isEmpty ? nil : token.lowercased()
    }

    // MARK: Internals

    private func markDirty() {
        unsavedMutations += 1
        if unsavedMutations >= Self.saveBatchInterval {
            flush()
        }
    }

    private func rebuildDeleteIndex() {
        deleteIndex.removeAll(keepingCapacity: true)
        indexedWords.removeAll(keepingCapacity: true)
        for (word, entry) in data.unigrams where entry.count >= 2 {
            indexWordIfNeeded(word)
        }
    }

    private func indexWordIfNeeded(_ word: String) {
        guard word.count >= 3, word.count <= 24, word.allSatisfy(\.isLetter),
              indexedWords.insert(word).inserted
        else { return }
        let chars = Array(word)
        for i in 0..<chars.count {
            var copy = chars
            copy.remove(at: i)
            deleteIndex[String(copy), default: []].append(word)
        }
    }

    private func trimUnigramsIfNeeded() {
        guard data.unigrams.count > TypingPersonalLMData.maximumUnigrams else { return }
        let keep = data.unigrams.sorted {
            if $0.value.count != $1.value.count { return $0.value.count > $1.value.count }
            return $0.value.lastTick > $1.value.lastTick
        }.prefix(TypingPersonalLMData.maximumUnigrams - 100)
        data.unigrams = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        rebuildDeleteIndex()
    }

    private func trimBigramsIfNeeded() {
        guard data.bigrams.count > TypingPersonalLMData.maximumBigramContexts else { return }
        let keep = data.bigrams.sorted { lhs, rhs in
            let lSum = lhs.value.values.reduce(0, +)
            let rSum = rhs.value.values.reduce(0, +)
            return lSum > rSum
        }.prefix(TypingPersonalLMData.maximumBigramContexts - 50)
        data.bigrams = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    private static func normalizeToken(_ token: String) -> String {
        token
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
    }

    private static func isLearnableToken(_ token: String) -> Bool {
        guard token.count >= 2, token.count <= 24 else { return false }
        var hasLetter = false
        for ch in token {
            if ch.isLetter {
                hasLetter = true
            } else if ch != "'" {
                return false
            }
        }
        return hasLetter
    }

    private static func extractWords(from text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for ch in text {
            if ch.isLetter || ch == "'" || ch == "\u{2019}" {
                current.append(ch == "\u{2019}" ? "'" : ch)
            } else if !current.isEmpty {
                let normalized = current.trimmingCharacters(in: CharacterSet(charactersIn: "'")).lowercased()
                if isLearnableToken(normalized) { words.append(normalized) }
                current = ""
            }
        }
        if !current.isEmpty {
            let normalized = current.trimmingCharacters(in: CharacterSet(charactersIn: "'")).lowercased()
            if isLearnableToken(normalized) { words.append(normalized) }
        }
        return words
    }
}
