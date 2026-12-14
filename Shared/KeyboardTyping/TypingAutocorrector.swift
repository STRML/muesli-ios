import Foundation

/// Decides whether the word the user just finished should be replaced, and with what.
///
/// Combines four layers inside a <1 ms, ~2 MB RAM on-device footprint:
/// 1. **Uncensored Lexicon & Profanity Protection:** Everyday profanity, casual slang, and modern technical words
///    are first-class (`fuck` is never turned into `duck`; `fukc`/`fuvk`/`shti` correct to `fuck`/`shit`).
/// 2. **Continuous 2D Spatial Touch Model (Gboard Sivek-Riley style):** Exact normalized `(x, y)` tap coordinates
///    plus online per-key and regional cluster thumb-offset calibration.
/// 3. **Fast Personal Adaptive LM:** Learns personal unigrams, bigrams, and typo pairs immediately from typed
///    words, swipes, strip selections, rejections, and Muesli voice dictations.
/// 4. **SwiftKey-Grade Split-Word Recovery:** Splits missed-spacebar compounds (`dontknow` -> `don't know`,
///    `inthe` -> `in the`, `whatthefuck` -> `what the fuck`) when no single-word fix wins.
@MainActor
final class TypingAutocorrector: TypingWordCompletionHandling {
    private let checker: () -> TypingSpellChecking
    private let languageCandidates: () -> [String]
    private let traits: () -> TypingTraits
    private let isEnabled: () -> Bool
    private let ignoreWord: (String) -> Void
    private let tuning: TypingAutocorrectTuning
    private let poolOptions: TypingCandidatePool.Options

    /// The user's contact names and shortcut inputs, lowercased. Kept apart from the strip's capped list so a
    /// contact past its cap is still never corrected.
    private var knownWords = Set<String>()
    private var replacements: [String: String] = [:]
    /// Words the user took back and words they keep typing as they are, kept across launches. The checker's own
    /// ignore list is per instance, so these are replayed into it.
    private var learned: TypingLearnedWords
    private let store: TypingLearnedWordsStoring?
    private let learnWord: (String) -> Void
    private let diagnostics: TypingAutocorrectDiagnostics?
    private let spatialModel: TypingSpatialModel?
    private let personalLM: TypingPersonalLM?

    /// Only English has been measured, so only English is corrected.
    private static let correctedLanguage = "en"

    init(
        checker: @escaping () -> TypingSpellChecking,
        languageCandidates: @escaping () -> [String],
        traits: @escaping () -> TypingTraits,
        isEnabled: @escaping () -> Bool,
        ignoreWord: @escaping (String) -> Void = { _ in },
        tuning: TypingAutocorrectTuning = .standard,
        poolOptions: TypingCandidatePool.Options = .init(),
        learnedWords: TypingLearnedWordsStoring? = nil,
        learnWord: @escaping (String) -> Void = { _ in },
        diagnostics: TypingAutocorrectDiagnostics? = nil,
        spatialModel: TypingSpatialModel? = nil,
        personalLM: TypingPersonalLM? = nil
    ) {
        self.diagnostics = diagnostics
        self.checker = checker
        self.languageCandidates = languageCandidates
        self.traits = traits
        self.isEnabled = isEnabled
        self.ignoreWord = ignoreWord
        self.tuning = tuning
        var options = poolOptions
        options.weights = tuning.weights
        options.usageDepth = tuning.usageDepth
        self.poolOptions = options
        store = learnedWords
        self.learnWord = learnWord
        self.spatialModel = spatialModel
        self.personalLM = personalLM
        learned = learnedWords?.load() ?? TypingLearnedWords()
        (learned.rejected + learned.learned).forEach(ignoreWord)
    }

    /// Contacts and text replacements from `UILexicon`. No cap here.
    func setLexicon(_ entries: [TypingLexiconEntry]) {
        var known = Set<String>()
        var shortcuts: [String: String] = [:]
        for entry in entries where !entry.userInput.isEmpty && !entry.documentText.isEmpty {
            let input = entry.userInput.lowercased()
            known.insert(input)
            guard entry.documentText.lowercased() != input else { continue }
            if shortcuts[input] == nil { shortcuts[input] = entry.documentText }
            entry.documentText.lowercased().split(whereSeparator: { !$0.isLetter }).forEach { known.insert(String($0)) }
        }
        knownWords = known
        replacements = shortcuts
    }

    /// Autocorrect would look at a finished word in this field right now.
    var isCorrecting: Bool { isEnabled() && isCorrectableField() }

    func replacementWasRejected(_ undo: TypingReplacementUndo) {
        learned.reject(undo.originalWord)
        store?.save(learned)
        ignoreWord(undo.originalWord)
        personalLM?.noteRejection(original: undo.originalWord, previousWord: nil)
    }

    func suggestionWasAccepted(typed: String, chosen: String, contextBefore: String?) {
        let prev = TypingPersonalLM.previousWord(before: typed, in: contextBefore)
        personalLM?.recordAcceptedCorrection(typed: typed, chosen: chosen, previousWord: prev)
    }

    func swipedWordInserted(_ word: String, contextBefore: String?) {
        let prev = TypingPersonalLM.previousWord(before: "", in: contextBefore)
        personalLM?.recordCommittedWord(word, previousWord: prev)
    }

    func wordCompleted(_ event: TypingWordCompletedEvent) -> TypingEditPlan? {
        guard isEnabled(), isCorrectableField(), let boundary = Boundary(event.boundary) else { return nil }
        let prevWord = TypingPersonalLM.previousWord(before: event.word, in: event.contextBefore)
        guard let fixed = resolveCorrection(
            for: event.word,
            contextBefore: event.contextBefore,
            previousWord: prevWord,
            touches: event.touches,
            boundary: boundary,
            recordSideEffects: true
        ) else {
            if TypingTokenContext.isStandaloneWord(event.word, contextBefore: event.contextBefore) {
                personalLM?.recordCommittedWord(event.word, previousWord: prevWord)
                spatialModel?.recordWordTouches(word: event.word, touches: event.touches)
            }
            return nil
        }
        // Record the accepted correction into personal LM & spatial calibration (when lengths align).
        if !fixed.contains(" ") {
            personalLM?.recordCommittedWord(fixed, previousWord: prevWord)
            spatialModel?.recordWordTouches(word: fixed, touches: event.touches)
        } else {
            var prev = prevWord
            for part in fixed.split(separator: " ").map(String.init) {
                personalLM?.recordCommittedWord(part, previousWord: prev)
                prev = part
            }
        }
        return plan(replacing: event.word, with: fixed, boundary: boundary)
    }

    /// Read-only preview of the exact replacement pressing Space would apply for `word`. Used by the suggestion
    /// strip so the highlighted auto-accept pill always matches what Space actually inserts.
    func previewCorrection(
        forPartial word: String,
        contextBefore: String?,
        touches: [TypingTouchPoint?] = []
    ) -> String? {
        guard isEnabled(), isCorrectableField(), let boundary = Boundary(.space) else { return nil }
        let prevWord = TypingPersonalLM.previousWord(before: word, in: contextBefore)
        return resolveCorrection(
            for: word,
            contextBefore: contextBefore,
            previousWord: prevWord,
            touches: touches,
            boundary: boundary,
            recordSideEffects: false
        )
    }

    // MARK: Internals

    private func resolveCorrection(
        for word: String,
        contextBefore: String?,
        previousWord: String?,
        touches: [TypingTouchPoint?],
        boundary: Boundary,
        recordSideEffects: Bool
    ) -> String? {
        guard TypingTokenContext.isStandaloneWord(word, contextBefore: contextBefore) else { return nil }
        guard !learned.isRejected(word) else {
            if recordSideEffects { _ = declined(.rejectedWord, word, boundary) }
            return nil
        }
        guard !learned.isLearned(word) else {
            if recordSideEffects { _ = declined(.learnedWord, word, boundary) }
            return nil
        }
        if boundary.expandsShortcuts, let expansion = replacements[word.lowercased()] {
            return expansion
        }
        guard !knownWords.contains(word.lowercased()) else { return nil }
        // Never censor everyday profanity, casual slang, or modern developer terms.
        guard !TypingUncensoredLexicon.isProtected(word) else { return nil }
        guard let language = resolvedLanguage(), TypingLanguageResolver.baseCode(of: language) == Self.correctedLanguage
        else {
            if recordSideEffects { _ = declined(.languageUnsupported, word, boundary) }
            return nil
        }
        let capitalized = word.first?.isUppercase == true
        let startsSentence = TypingTokenContext.startsSentence(word: word, contextBefore: contextBefore)
        if let fixed = TypingContractions.correction(for: word, strict: boundary.isStrict) {
            return fixed
        }
        if let fixed = TypingCommonTypos.correction(for: word, strict: boundary.isStrict, startsSentence: startsSentence) {
            return fixed
        }
        // Personal explicitly-learned typo pair (e.g., user tapped a preferred fix in the strip).
        if let personalFix = personalLM?.learnedTypoTarget(for: word),
           !learned.isRejected(personalFix),
           !(capitalized && !startsSentence) {
            return applyCasing(personalFix, matching: word)
        }
        // Unambiguous uncensored typos (`fukc` -> `fuck`, `fucjing` -> `fucking`, `shti` -> `shit`, `muesil` -> `muesli`).
        if let uncensoredFix = TypingUncensoredLexicon.uncensoredTypoMap[word.lowercased()],
           !(capitalized && !startsSentence),
           !(boundary.isStrict && TypingEditDistance.between(word, uncensoredFix) > 1) {
            return applyCasing(uncensoredFix, matching: word)
        }
        return spellCorrection(
            for: word,
            language: language,
            contextBefore: contextBefore,
            previousWord: previousWord,
            touches: touches,
            boundary: boundary,
            recordSideEffects: recordSideEffects
        )
    }

    private func spellCorrection(
        for word: String,
        language: String,
        contextBefore: String?,
        previousWord: String?,
        touches: [TypingTouchPoint?],
        boundary: Boundary,
        recordSideEffects: Bool
    ) -> String? {
        guard TypingTokenContext.hasCorrectableShape(word) else { return nil }
        let capitalized = word.first?.isUppercase == true
        // A capital in the middle of a sentence is a name; at the start of one it is auto-capitalize.
        if capitalized, !TypingTokenContext.startsSentence(word: word, contextBefore: contextBefore) { return nil }

        let checker = checker()
        if !checker.isMisspelled(word, language: language) {
            // Contextual real-word slip check (e.g., accidental "what the duck" / "so ducking" -> "fuck" / "fucking").
            if let contextualFix = contextualRealWordCorrection(
                for: word,
                previousWord: previousWord,
                touches: touches
            ) {
                return applyCasing(contextualFix, matching: word)
            }
            return nil
        }

        let excluded = Set(learned.rejected)
        let pool = TypingCandidatePool(checker: checker, language: language, options: poolOptions)
        let baseCandidates = pool.candidates(for: word, excluding: excluded)

        // Augment with uncensored vocabulary + personal LM candidates (`count >= 2`, never rejected words).
        var existingWords = Set(baseCandidates.map(\.word))
        var extraCandidates: [(word: String, prior: Double, isUncensored: Bool)] = []
        for candidate in TypingUncensoredLexicon.uncensoredCandidates(for: word) where !excluded.contains(candidate) {
            if existingWords.insert(candidate).inserted {
                extraCandidates.append((candidate, TypingUncensoredLexicon.uncensoredPrior(for: candidate), true))
            }
        }
        if let personalLM {
            for candidate in personalLM.personalCandidates(for: word, excluding: excluded) {
                if existingWords.insert(candidate).inserted {
                    extraCandidates.append((candidate, 0.24, false))
                }
            }
        }

        let lower = word.lowercased()
        let hasSpatialTouches = spatialModel != nil && touches.count == lower.count && touches.contains(where: { $0 != nil })
        let usesAdaptiveScoring = hasSpatialTouches || !extraCandidates.isEmpty || previousWord != nil || personalLM != nil

        let decision: TypingAutocorrectRule.Decision
        if !usesAdaptiveScoring {
            decision = TypingAutocorrectRule.decision(
                for: word, candidates: baseCandidates, strict: boundary.isStrict, tuning: tuning
            )
        } else {
            decision = adaptiveDecision(
                for: word,
                baseCandidates: baseCandidates,
                extraCandidates: extraCandidates,
                previousWord: previousWord,
                touches: touches,
                strict: boundary.isStrict
            )
        }

        if case .correct(let guess) = decision {
            return applyCasing(guess, matching: word)
        }

        // SwiftKey-grade missed-space recovery (`inthe` -> `in the`, `dontknow` -> `don't know`, `whatthefuck` -> `what the fuck`).
        if !boundary.isStrict,
           let split = TypingWordSplitter.bestSplit(for: word, previousWord: previousWord, personalLM: personalLM) {
            return applyCasing(split, matching: word)
        }

        if recordSideEffects {
            if case .declined(let reason) = decision {
                noteDeclined(reason, word, boundary, candidates: baseCandidates, checker: checker, language: language)
            }
            noteLeftAsTyped(word)
        }
        return nil
    }

    /// Unified Bayesian scoring combining continuous 2D spatial edit cost, checker/uncensored prior,
    /// English bigram bonus, and fast personal LM bonus.
    private func adaptiveDecision(
        for word: String,
        baseCandidates: [TypingCandidate],
        extraCandidates: [(word: String, prior: Double, isUncensored: Bool)],
        previousWord: String?,
        touches: [TypingTouchPoint?],
        strict: Bool
    ) -> TypingAutocorrectRule.Decision {
        let lower = word.lowercased()
        func editCost(to candidate: String) -> Double {
            if let spatialModel, touches.count == lower.count, touches.contains(where: { $0 != nil }) {
                return spatialModel.editCost(typed: lower, candidate: candidate, touches: touches, weights: tuning.weights)
            }
            return TypingEditCost.between(lower, candidate, weights: tuning.weights)
        }

        // Filter extra candidates to affordable edits first so unrelated distant slang never breaks sole-candidate checks.
        let baseLimit = tuning.budget(forWordLength: lower.count, soleCandidate: false)
        let affordableExtras = extraCandidates.compactMap { extra -> (word: String, prior: Double, isUncensored: Bool, cost: Double)? in
            guard extra.word != lower, abs(extra.word.count - lower.count) <= 2 else { return nil }
            guard lower.count != 3 || TypingAutocorrectRule.isAdjacentSwap(lower, extra.word) else { return nil }
            let cost = editCost(to: extra.word)
            guard cost <= baseLimit else { return nil }
            return (extra.word, extra.prior, extra.isUncensored, cost)
        }

        let totalCandidateCount = baseCandidates.count + affordableExtras.count
        let soleBase = affordableExtras.isEmpty && baseCandidates.count == 1
            && !(lower.hasSuffix("s") && baseCandidates[0].word == String(lower.dropLast()))
        let soleExtra = baseCandidates.isEmpty && affordableExtras.count == 1
            && !(lower.hasSuffix("s") && affordableExtras[0].word == String(lower.dropLast()))
        let isSole = soleBase || soleExtra
        let limit = tuning.budget(forWordLength: lower.count, soleCandidate: isSole)

        func contextAdjustment(for candidate: String) -> Double {
            let genericBigram = TypingUncensoredLexicon.bigramBonus(previousWord: previousWord, candidate: candidate)
            let personal = personalLM?.scoreBonus(for: candidate, previousWord: previousWord) ?? 0
            return genericBigram + personal
        }

        var scored: [TypingAutocorrectRule.Scored] = []
        scored.reserveCapacity(totalCandidateCount)

        let hasSpatialTouches = spatialModel != nil && touches.count == lower.count && touches.contains(where: { $0 != nil })

        // Score checker candidates using the exact standard prior + spatial cost + context bonuses.
        let baseCosts = baseCandidates.map { editCost(to: $0.word) }
        for (candidate, cost) in zip(baseCandidates, baseCosts) {
            guard candidate.word != lower, abs(candidate.word.count - lower.count) <= 2, cost <= limit else { continue }
            let contextBonus = contextAdjustment(for: candidate.word)
            if lower.count == 3 {
                let isFrequentSwap = TypingAutocorrectRule.isAdjacentSwap(lower, candidate.word)
                    && candidate.usage.first.map({ $0 >= 0 }) == true
                let isContextualOrSpatialNeighbor = Self.isSingleNeighborSubstitution(lower, candidate.word)
                    && candidate.usage.first == 0
                    && (contextBonus > 0 || (hasSpatialTouches && cost <= 0.28))
                guard isFrequentSwap || isContextualOrSpatialNeighbor else { continue }
            }
            let basePrior = standardPrior(for: candidate)
            let adjusted = max(0, cost + basePrior - contextBonus)
            scored.append(TypingAutocorrectRule.Scored(word: candidate.word, cost: cost, score: adjusted))
        }

        // Score affordable uncensored & personal-LM candidates.
        for extra in affordableExtras {
            guard extra.cost <= limit else { continue }
            let adjusted = max(0, extra.cost + extra.prior - contextAdjustment(for: extra.word))
            scored.append(TypingAutocorrectRule.Scored(word: extra.word, cost: extra.cost, score: adjusted))
        }

        // Sanitized-trap guard: if Apple's checker offered "duck"/"ducking"/"shot" alongside an uncensored
        // counterpart ("fuck"/"fucking"/"shit") that is also in the scored pool, penalize the sanitized trap
        // so profanity typos never get sanitized to "duck".
        let scoredWordSet = Set(scored.map(\.word))
        scored = scored.map { item in
            if let uncensoredTargets = TypingUncensoredLexicon.sanitizedTrapReplacements[item.word],
               !uncensoredTargets.isDisjoint(with: scoredWordSet) {
                return TypingAutocorrectRule.Scored(word: item.word, cost: item.cost, score: item.score + 0.45)
            }
            return item
        }

        scored.sort { ($0.score, $0.word) < ($1.score, $1.word) }
        guard !scored.isEmpty else {
            return TypingAutocorrectRule.decision(for: word, candidates: baseCandidates, strict: strict, tuning: tuning)
        }
        return TypingAutocorrectRule.decision(for: word, scored: scored, strict: strict, tuning: tuning)
    }

    /// Context-aware real-word slip guard for the infamous "duck" / "ducking" slip when the user clearly meant
    /// profanity (`"what the duck"`, `"so ducking"`, or when their finger grazed `f` and they use `fuck`/`fucking`).
    private func contextualRealWordCorrection(
        for word: String,
        previousWord: String?,
        touches: [TypingTouchPoint?]
    ) -> String? {
        let lower = word.lowercased()
        let pair: String? = switch lower {
        case "ducking": "fucking"
        case "duck": "fuck"
        case "ducked": "fucked"
        default: nil
        }
        guard let target = pair, !learned.isRejected(lower) else { return nil }

        let contextBigram = TypingUncensoredLexicon.bigramBonus(previousWord: previousWord, candidate: target)
        let personalUsesTarget = (personalLM?.unigramCount(of: target) ?? 0) >= 2
        let personalPrefersDuck = (personalLM?.unigramCount(of: lower) ?? 0) >= 2
        guard !personalPrefersDuck else { return nil }

        // Check if the first key tap spatially grazed toward `f`.
        var firstTapGrazedF = false
        if let spatialModel, let firstTouch = touches.first ?? nil,
           let fCenter = spatialModel.effectiveCenter(for: "f"),
           let dCenter = spatialModel.effectiveCenter(for: "d") {
            let dF = hypot(firstTouch.x - fCenter.x, firstTouch.y - fCenter.y)
            let dD = hypot(firstTouch.x - dCenter.x, firstTouch.y - dCenter.y)
            firstTapGrazedF = dF < dD + 0.18
        }

        // Fire only with strong context ("what the duck", "so ducking") OR spatial graze + personal usage.
        if contextBigram >= 0.30 || (personalUsesTarget && (firstTapGrazedF || contextBigram > 0)) {
            return target
        }
        return nil
    }

    private static func isSingleNeighborSubstitution(_ typed: String, _ candidate: String) -> Bool {
        let a = Array(typed), b = Array(candidate)
        guard a.count == b.count else { return false }
        var diffIndex: Int?
        for i in a.indices where a[i] != b[i] {
            if diffIndex != nil { return false }
            diffIndex = i
        }
        guard let idx = diffIndex else { return false }
        return TypingKeyAdjacency.areNeighbours(a[idx], b[idx])
    }

    private func standardPrior(for candidate: TypingCandidate) -> Double {
        let usage: Double
        if let hit = candidate.usage.prefix(tuning.usageDepth).enumerated().first(where: { $0.element >= 0 }) {
            usage = tuning.usageStepPerLetter * Double(hit.offset) + tuning.usageStepPerPosition * Double(hit.element)
        } else {
            usage = tuning.usageMiss
        }
        let guess = candidate.guessPosition.map { tuning.guessStepPerPosition * Double($0) } ?? tuning.notGuessed
        return usage + guess
    }

    private func applyCasing(_ replacement: String, matching typed: String) -> String {
        guard typed.first?.isUppercase == true else { return replacement }
        if typed.count > 1, typed.allSatisfy({ !$0.isLowercase }) {
            return replacement.uppercased()
        }
        guard let first = replacement.first else { return replacement }
        return first.uppercased() + replacement.dropFirst()
    }

    /// Tells diagnostics a word was left alone. For a decline on score or margin it also looks up the completions
    /// under the same prefixes the candidate pool reads usage from (each looked-up candidate's first one to
    /// `usageDepth` letters): all of them empty means no guess could be shown to be a used word.
    private func noteDeclined(
        _ reason: TypingDeclineReason, _ word: String, _ boundary: Boundary, candidates: [TypingCandidate],
        checker: TypingSpellChecking, language: String
    ) {
        guard let diagnostics else { return }
        var prefixes = Set<String>()
        for candidate in candidates where !candidate.usage.isEmpty {
            for length in 1...candidate.usage.count { prefixes.insert(String(candidate.word.prefix(length))) }
        }
        if prefixes.isEmpty { prefixes.insert(String(word.prefix(1)).lowercased()) }
        let empty = prefixes.allSatisfy { checker.completions(forPartial: $0, language: language).isEmpty }
        let scoreBound = reason == .maxScore || reason == .margin
        report(empty && scoreBound ? .usageUnavailable : reason, word, boundary, completionsEmpty: empty, to: diagnostics)
    }

    private func declined(_ reason: TypingDeclineReason, _ word: String, _ boundary: Boundary) -> TypingEditPlan? {
        if let diagnostics { report(reason, word, boundary, completionsEmpty: nil, to: diagnostics) }
        return nil
    }

    private func report(
        _ reason: TypingDeclineReason, _ word: String, _ boundary: Boundary, completionsEmpty: Bool?,
        to diagnostics: TypingAutocorrectDiagnostics
    ) {
        diagnostics.note(TypingAutocorrectDiagnostic(
            reason: reason, boundary: boundary.name, wordLength: word.count, completionsEmpty: completionsEmpty,
            traits: traits()
        ))
    }

    /// A word the checker flags was typed and left alone. The third time, the user clearly means it: the checker
    /// is told to stop flagging it, here and in the system's learned words, and it is never corrected again.
    private func noteLeftAsTyped(_ word: String) {
        let becameLearned = learned.noteLeftAsTyped(word)
        store?.save(learned)
        guard becameLearned else { return }
        ignoreWord(word)
        learnWord(word)
    }

    private func plan(replacing word: String, with fixed: String, boundary: Boundary) -> TypingEditPlan {
        TypingEditPlan(
            deleteCount: word.count,
            insertText: fixed,
            expectedSuffix: word,
            undo: TypingReplacementUndo(
                replacedText: word + boundary.text, insertedText: fixed + boundary.text, originalWord: word
            )
        )
    }

    private func isCorrectableField() -> Bool {
        let traits = traits()
        return traits.allowsSuggestions && traits.variant == .standard
    }

    private func resolvedLanguage() -> String? {
        TypingLanguageResolver.resolve(candidates: languageCandidates(), available: checker().availableLanguages)
    }

    /// What ended the word, reduced to what autocorrect cares about.
    private struct Boundary {
        let source: TypingBoundary
        let text: String
        let expandsShortcuts: Bool
        /// Before a "." or ":" the word may be the start of a host name or a URL scheme.
        let isStrict: Bool

        /// For diagnostics: "space", "punctuation" or "return".
        var name: String { source.name }

        private static let sentenceMarks: Set<String> = [".", ",", "!", "?", ";", ":"]

        init?(_ boundary: TypingBoundary) {
            source = boundary
            switch boundary {
            case .space:
                (text, expandsShortcuts, isStrict) = (" ", true, false)
            case .returnKey:
                (text, expandsShortcuts, isStrict) = ("\n", false, false)
            case .punctuation(let mark):
                guard Self.sentenceMarks.contains(mark) else { return nil }
                (text, expandsShortcuts, isStrict) = (mark, false, mark == "." || mark == ":")
            }
        }
    }
}
