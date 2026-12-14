import Foundation

/// A normalized touch coordinate in letter-grid space (`x` in `0...10`, `y` in `0...3`).
struct TypingTouchPoint: Sendable, Equatable, Codable {
    let x: Double
    let y: Double
}

/// Persisted online spatial calibration profile (Gboard Sivek & Riley, MobileHCI 2022):
/// learns per-key 2D offset means plus 6 regional cluster offset means so rarely typed keys immediately inherit
/// left/right thumb drift without overfitting.
struct TypingSpatialProfile: Codable, Equatable, Sendable {
    struct Offset: Codable, Equatable, Sendable {
        var dx: Double = 0
        var dy: Double = 0
        var count: Int = 0
    }

    var keyOffsets: [String: Offset] = [:]
    var clusterOffsets: [String: Offset] = [:]
}

@MainActor
protocol TypingSpatialProfileStoring: AnyObject {
    func load() -> TypingSpatialProfile
    func save(_ profile: TypingSpatialProfile)
}

@MainActor
final class TypingSpatialProfileDefaults: TypingSpatialProfileStoring {
    static let defaultKey = "muesli.keyboard.spatialProfile.v1"

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = TypingSpatialProfileDefaults.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> TypingSpatialProfile {
        guard let data = defaults.data(forKey: key),
              let profile = try? JSONDecoder().decode(TypingSpatialProfile.self, from: data)
        else { return TypingSpatialProfile() }
        return profile
    }

    func save(_ profile: TypingSpatialProfile) {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Continuous 2D Gaussian-inspired spatial touch model with online thumb-offset adaptation.
@MainActor
final class TypingSpatialModel {
    private static let ewmaAlpha = 0.08
    private static let maxOffsetClamp = 0.42
    private static let maxObservationDistance = 1.15
    private static let keyBlendFullCount = 12.0
    private static let clusterBlendFullCount = 16.0
    private static let saveBatchInterval = 8
    private static let deadCenterRadius = 0.28
    private static let spatialCandidateRadius = 0.96
    private static let maxPrefixPull = 0.16

    /// Lazy prefix -> next-letter probability map (prefixes of length 1...4) built once from the uncensored
    /// frequency lexicon so border grazes invisibly snap toward likely next letters right at touch-down.
    private static let nextLetterProbabilities: [String: [Character: Double]] = {
        var counts: [String: [Character: Double]] = [:]
        var allWords: [(String, Double)] = []
        allWords.reserveCapacity(TypingSwipeLexicon.words.count + TypingUncensoredLexicon.uncensoredExtras.count)
        for (rank, word) in TypingSwipeLexicon.words.enumerated() {
            let weight = 1.0 / log2(Double(rank) + 3.0)
            allWords.append((word.lowercased(), weight))
        }
        for (offset, word) in TypingUncensoredLexicon.uncensoredExtras.enumerated() {
            let weight = offset < 55 ? 0.18 : 0.08
            allWords.append((word.lowercased(), weight))
        }
        for (word, weight) in allWords where word.count >= 2 {
            let chars = Array(word)
            let maxPrefix = min(4, chars.count - 1)
            for len in 1...maxPrefix {
                let prefix = String(chars[0..<len])
                let next = chars[len]
                guard next.isLetter else { continue }
                counts[prefix, default: [:]][next, default: 0] += weight
            }
        }
        var probs: [String: [Character: Double]] = [:]
        probs.reserveCapacity(counts.count)
        for (prefix, map) in counts {
            let total = map.values.reduce(0, +)
            guard total > 0 else { continue }
            var normalized: [Character: Double] = [:]
            for (ch, val) in map {
                normalized[ch] = val / total
            }
            probs[prefix] = normalized
        }
        return probs
    }()

    private(set) var profile: TypingSpatialProfile
    private let store: TypingSpatialProfileStoring?
    private var unsavedUpdates = 0

    /// Canonical QWERTY letter centers in `0...10 × 0...3` letter-grid coordinates, read directly from `TypingLayout`.
    static let canonicalCenters: [Character: TypingTouchPoint] = {
        let rows = TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: true)
        var centers: [Character: TypingTouchPoint] = [:]
        for (rowIndex, row) in rows.prefix(3).enumerated() {
            let totalWeight = row.reduce(0.0) { $0 + $1.weight }
            guard totalWeight > 0 else { continue }
            var offset = 0.0
            for key in row {
                defer { offset += key.weight }
                guard case .character(let text) = key.action, text.count == 1,
                      let letter = text.first, letter.isLetter
                else { continue }
                let nx = (offset + key.weight * 0.5) / totalWeight * 10.0
                let ny = Double(rowIndex) + 0.5
                centers[Character(letter.lowercased())] = TypingTouchPoint(x: nx, y: ny)
            }
        }
        return centers
    }()

    init(store: TypingSpatialProfileStoring? = nil) {
        self.store = store
        self.profile = store?.load() ?? TypingSpatialProfile()
    }

    /// The user's personalized target center for `letter`, blending canonical center + regional cluster drift
    /// + per-key drift (smoothly ramping with sample count so noisy early taps never distort hit centers).
    func effectiveCenter(for letter: Character) -> TypingTouchPoint? {
        let lower = Character(letter.lowercased())
        guard let base = Self.canonicalCenters[lower] else { return nil }
        let clusterKey = Self.clusterID(for: base)
        let cluster = profile.clusterOffsets[clusterKey] ?? .init()
        let key = profile.keyOffsets[String(lower)] ?? .init()

        let clusterWeight = min(1.0, Double(cluster.count) / Self.clusterBlendFullCount)
        let keyWeight = min(1.0, Double(key.count) / Self.keyBlendFullCount)
        // Per-key offset smoothly takes over from the regional cluster offset as evidence grows.
        let dx = key.dx * keyWeight + cluster.dx * clusterWeight * (1.0 - keyWeight * 0.65)
        let dy = key.dy * keyWeight + cluster.dy * clusterWeight * (1.0 - keyWeight * 0.65)
        return TypingTouchPoint(
            x: base.x + Self.clamp(dx),
            y: base.y + Self.clamp(dy)
        )
    }

    /// Live dynamic invisible hit-target resolution: combines your personalized 2D thumb centers with gentle
    /// prefix-driven target expansion in border zones, while strictly honoring dead-center taps.
    func resolveLetter(
        at touch: TypingTouchPoint,
        staticLetter: Character,
        partialPrefix: String
    ) -> Character {
        let staticLower = Character(staticLetter.lowercased())
        guard let staticCenter = effectiveCenter(for: staticLower) else { return staticLower }
        let dStatic = hypot(touch.x - staticCenter.x, touch.y - staticCenter.y)
        // A dead-center tap on the user's personalized target is always intentional.
        if dStatic <= Self.deadCenterRadius { return staticLower }

        let lowerPrefix = partialPrefix.lowercased()
        let nextProbs: [Character: Double]?
        if !lowerPrefix.isEmpty, lowerPrefix.count <= 4, lowerPrefix.allSatisfy(\.isLetter) {
            nextProbs = Self.nextLetterProbabilities[lowerPrefix]
        } else if lowerPrefix.count > 4, lowerPrefix.allSatisfy(\.isLetter) {
            nextProbs = Self.nextLetterProbabilities[String(lowerPrefix.prefix(4))]
        } else {
            nextProbs = nil
        }

        // Only evaluate staticLetter and its immediate physical neighborhood.
        var bestLetter = staticLower
        var bestScore = dStatic - prefixPull(for: staticLower, probs: nextProbs)

        for candidate in TypingKeyAdjacency.neighbours(of: staticLower) {
            guard let center = effectiveCenter(for: candidate) else { continue }
            let d = hypot(touch.x - center.x, touch.y - center.y)
            guard d <= Self.spatialCandidateRadius else { continue }
            let score = d - prefixPull(for: candidate, probs: nextProbs)
            if score < bestScore {
                bestScore = score
                bestLetter = candidate
            }
        }
        return bestLetter
    }

    private func prefixPull(for letter: Character, probs: [Character: Double]?) -> Double {
        guard let p = probs?[letter], p > 0 else { return 0 }
        // Gentle non-linear pull: high-probability next letters expand their invisible border by up to 0.16 key-widths.
        return Self.maxPrefixPull * sqrt(min(1.0, p * 2.2))
    }

    /// Continuous substitution cost using the actual 2D landing point vs the candidate's personalized key center.
    /// A border graze between two adjacent keys drops substitution cost from ~0.40 down to ~0.10–0.20, while a
    /// dead-center hit on the typed key preserves deliberate intent (~0.62–0.75).
    func substitutionCost(
        typed: Character,
        candidate: Character,
        touch: TypingTouchPoint?,
        weights: TypingEditWeights
    ) -> Double {
        if typed == candidate { return 0 }
        guard let touch,
              let candCenter = effectiveCenter(for: candidate),
              let typedCenter = effectiveCenter(for: typed)
        else {
            return Self.staticSubstitutionCost(typed: typed, candidate: candidate, weights: weights)
        }
        let dCand = hypot(touch.x - candCenter.x, touch.y - candCenter.y)
        let dTyped = hypot(touch.x - typedCenter.x, touch.y - typedCenter.y)

        if dCand <= 0.72 {
            // Finger landed inside or right on the edge of the candidate's personalized target.
            let advantage = max(0, dTyped - dCand)
            return max(0.06, 0.14 + 0.22 * dCand - 0.12 * advantage)
        }
        if dCand <= 1.25 {
            // Near neighbor / thumb graze: smoothly scale by distance and relative closeness.
            let ratio = dCand / max(0.25, dTyped + dCand)
            let base = 0.20 + 0.48 * (dCand - 0.55) + 0.16 * max(0, ratio - 0.5)
            return min(weights.substitution, max(0.14, base))
        }
        // Farther away: respect static vowel / non-neighbor weights, nudged up slightly for dead-center taps.
        let staticCost = Self.staticSubstitutionCost(typed: typed, candidate: candidate, weights: weights)
        if dTyped < 0.28 {
            return min(weights.substitution + 0.15, staticCost + 0.10)
        }
        return staticCost
    }

    /// Optimal string alignment edit cost using continuous spatial substitution costs where touch samples exist.
    func editCost(
        typed: String,
        candidate: String,
        touches: [TypingTouchPoint?],
        weights: TypingEditWeights = TypingEditWeights()
    ) -> Double {
        let s = Array(typed.lowercased())
        let t = Array(candidate.lowercased())
        if s.isEmpty || t.isEmpty { return Double(s.count + t.count) }
        guard touches.count == s.count, touches.contains(where: { $0 != nil }) else {
            return TypingEditCost.between(typed, candidate, weights: weights)
        }

        var twoBack = [Double](repeating: 0, count: t.count + 1)
        var previous = [0.0]
        for j in 1...t.count {
            previous.append(previous[j - 1] + Self.insertionCost(j, t: t, weights: weights))
        }
        var leading = 0.0
        for i in 1...s.count {
            leading += Self.deletionCost(i, s: s, weights: weights)
            var row = [Double](repeating: leading, count: t.count + 1)
            for j in 1...t.count {
                let sub = substitutionCost(
                    typed: s[i - 1],
                    candidate: t[j - 1],
                    touch: touches[i - 1],
                    weights: weights
                ) + (i == 1 && s[i - 1] != t[j - 1] ? weights.firstLetter * 0.75 : 0)
                var best = min(
                    previous[j] + Self.deletionCost(i, s: s, weights: weights),
                    row[j - 1] + Self.insertionCost(j, t: t, weights: weights),
                    previous[j - 1] + sub
                )
                if i > 1, j > 1, s[i - 1] == t[j - 2], s[i - 2] == t[j - 1], s[i - 1] != s[i - 2] {
                    best = min(best, twoBack[j - 2] + weights.transposition + (i == 2 ? weights.firstLetter : 0))
                }
                row[j] = best
            }
            twoBack = previous
            previous = row
        }
        return previous[t.count]
    }

    /// Online calibration update from a committed word whose letters align 1:1 with the recorded taps.
    func recordWordTouches(word: String, touches: [TypingTouchPoint?]) {
        let letters = Array(word.lowercased())
        guard letters.count == touches.count, !letters.isEmpty else { return }
        var updated = false
        for (letter, maybeTouch) in zip(letters, touches) {
            guard let touch = maybeTouch, let base = Self.canonicalCenters[letter] else { continue }
            let dx = touch.x - base.x
            let dy = touch.y - base.y
            // Ignore wild outlier taps (e.g., transpositions or accidental palms) so they never poison offsets.
            guard hypot(dx, dy) <= Self.maxObservationDistance else { continue }

            let keyName = String(letter)
            var keyStat = profile.keyOffsets[keyName] ?? .init()
            let alphaKey = keyStat.count < 6 ? 1.0 / Double(keyStat.count + 2) : Self.ewmaAlpha
            keyStat.dx = Self.clamp(keyStat.dx * (1 - alphaKey) + dx * alphaKey)
            keyStat.dy = Self.clamp(keyStat.dy * (1 - alphaKey) + dy * alphaKey)
            keyStat.count = min(keyStat.count + 1, 10_000)
            profile.keyOffsets[keyName] = keyStat

            let clusterName = Self.clusterID(for: base)
            var clusterStat = profile.clusterOffsets[clusterName] ?? .init()
            let alphaCluster = clusterStat.count < 10 ? 1.0 / Double(clusterStat.count + 3) : Self.ewmaAlpha * 0.5
            clusterStat.dx = Self.clamp(clusterStat.dx * (1 - alphaCluster) + dx * alphaCluster)
            clusterStat.dy = Self.clamp(clusterStat.dy * (1 - alphaCluster) + dy * alphaCluster)
            clusterStat.count = min(clusterStat.count + 1, 50_000)
            profile.clusterOffsets[clusterName] = clusterStat
            updated = true
        }
        guard updated else { return }
        unsavedUpdates += 1
        if unsavedUpdates >= Self.saveBatchInterval {
            flush()
        }
    }

    func flush() {
        guard unsavedUpdates > 0 else { return }
        unsavedUpdates = 0
        store?.save(profile)
    }

    // MARK: Helpers

    private static func clusterID(for point: TypingTouchPoint) -> String {
        let row = min(2, max(0, Int(point.y)))
        let side = point.x < 5.0 ? "L" : "R"
        return "\(row)\(side)"
    }

    private static func clamp(_ delta: Double) -> Double {
        min(max(delta, -maxOffsetClamp), maxOffsetClamp)
    }

    private static func staticSubstitutionCost(
        typed: Character,
        candidate: Character,
        weights: TypingEditWeights
    ) -> Double {
        if TypingKeyAdjacency.areNeighbours(typed, candidate) { return weights.neighbourSubstitution }
        if "aeiou".contains(typed), "aeiou".contains(candidate) { return weights.vowelSubstitution }
        return weights.substitution
    }

    private static func deletionCost(_ i: Int, s: [Character], weights: TypingEditWeights) -> Double {
        let letter = s[i - 1]
        let repeats = (i > 1 && s[i - 2] == letter) || (i < s.count && s[i] == letter)
        let isInteriorNeighbor = i > 1 && i < s.count
            && (TypingKeyAdjacency.areNeighbours(letter, s[i - 2]) || TypingKeyAdjacency.areNeighbours(letter, s[i]))
        let base: Double = if repeats {
            weights.doubledDeletion
        } else if isInteriorNeighbor {
            weights.neighborDeletion
        } else {
            weights.deletion
        }
        return base + (i == 1 ? weights.firstLetter : 0)
    }

    private static func insertionCost(_ j: Int, t: [Character], weights: TypingEditWeights) -> Double {
        let letter = t[j - 1]
        let repeats = (j > 1 && t[j - 2] == letter) || (j < t.count && t[j] == letter)
        return (repeats ? weights.doubledInsertion : weights.insertion) + (j == 1 ? weights.firstLetter : 0)
    }
}
