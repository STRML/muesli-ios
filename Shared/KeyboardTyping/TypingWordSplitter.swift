import Foundation

/// SwiftKey-style missed-spacebar recovery (`inthe` -> `in the`, `dontknow` -> `don't know`,
/// `whatthefuck` -> `what the fuck`).
///
/// Only runs on misspelled words that have no strong single-word correction, and enforces strict frequency +
/// bigram gating so genuine unknown single words (`kubectl`, `dotfiles`, `worktree`) are never split.
enum TypingWordSplitter {
    private static let maxSingleHalfRank = 1_400
    private static let allowedSingleLetterLeft: Set<String> = ["i", "a"]

    /// Returns the best space-separated split for a misspelled lowercase word, or nil if no high-confidence split exists.
    @MainActor
    static func bestSplit(
        for word: String,
        previousWord: String?,
        personalLM: TypingPersonalLM?
    ) -> String? {
        let lower = word.lowercased()
        guard lower.count >= 4, lower.count <= 22, lower.allSatisfy(\.isLetter) else { return nil }
        guard !TypingUncensoredLexicon.isKnownWord(lower) else { return nil }

        let chars = Array(lower)
        var bestText: String?
        var bestScore = Double.infinity

        // 1. Two-word splits: `left + right`
        for splitIndex in 1..<(chars.count) {
            let rawLeft = String(chars[0..<splitIndex])
            let rawRight = String(chars[splitIndex..<chars.count])
            guard rawRight.count >= 2 else { continue }
            if rawLeft.count == 1, !allowedSingleLetterLeft.contains(rawLeft) { continue }

            guard let left = resolvePart(rawLeft, personalLM: personalLM),
                  let right = resolvePart(rawRight, personalLM: personalLM)
            else { continue }

            // Require an actual natural English bigram, a learned personal bigram, or a contraction left half
            // so genuine compound words (`backend`, `readme`, `worktree`) are never falsely split.
            let isContractionLeft = left.isContraction
            let bigramBonus = TypingUncensoredLexicon.bigramBonus(previousWord: left.lower, candidate: right.lower)
                + (personalLM?.bigramCount(previousWord: left.lower, word: right.lower) ?? 0 > 0 ? 0.35 : 0)
            guard bigramBonus > 0 || isContractionLeft else { continue }
            guard left.rank <= maxSingleHalfRank, right.rank <= maxSingleHalfRank else { continue }
            if rawLeft.count == 1 {
                guard bigramBonus >= 0.24 else { continue }
            }

            let prevBonus = TypingUncensoredLexicon.bigramBonus(previousWord: previousWord, candidate: left.lower)
            let score = left.cost + right.cost - bigramBonus * 1.4 - prevBonus * 0.5
            if score < bestScore {
                bestScore = score
                let leftDisplay = rawLeft == "i" ? "I" : left.display
                bestText = "\(leftDisplay) \(right.display)"
            }
        }

        // 2. Three-word splits for common 3-part misses (`whatthefuck`, `inthemiddle`, `outofthe`, `ontheway`)
        if chars.count >= 6 {
            for i in 1..<(chars.count - 3) {
                let rawA = String(chars[0..<i])
                if rawA.count == 1, !allowedSingleLetterLeft.contains(rawA) { continue }
                guard let partA = resolvePart(rawA, personalLM: personalLM), partA.rank < 260 else { continue }

                for j in (i + 2)..<(chars.count - 1) {
                    let rawB = String(chars[i..<j])
                    let rawC = String(chars[j..<chars.count])
                    guard rawC.count >= 2,
                          let partB = resolvePart(rawB, personalLM: personalLM), partB.rank < 180,
                          let partC = resolvePart(rawC, personalLM: personalLM), partC.rank < 600
                    else { continue }

                    let bgAB = TypingUncensoredLexicon.bigramBonus(previousWord: partA.lower, candidate: partB.lower)
                    let bgBC = TypingUncensoredLexicon.bigramBonus(previousWord: partB.lower, candidate: partC.lower)
                    guard bgAB > 0 || bgBC > 0 else { continue }

                    let score = partA.cost + partB.cost + partC.cost - (bgAB + bgBC) * 1.3 + 0.12
                    if score < bestScore {
                        bestScore = score
                        let aDisplay = rawA == "i" ? "I" : partA.display
                        bestText = "\(aDisplay) \(partB.display) \(partC.display)"
                    }
                }
            }
        }

        // Require a crisp confidence threshold so accidental splits don't happen on domain compounds.
        guard bestScore <= 0.72 else { return nil }
        return bestText
    }

    private struct ResolvedPart {
        let lower: String
        let display: String
        let rank: Int
        let cost: Double
        let isContraction: Bool
    }

    @MainActor
    private static func resolvePart(_ raw: String, personalLM: TypingPersonalLM?) -> ResolvedPart? {
        // Check contractions first (`dont` -> `don't`, `im` -> `I'm`, `cant` -> `can't`).
        if let contraction = TypingContractions.correction(for: raw, strict: false) {
            let lower = contraction.lowercased()
            return ResolvedPart(lower: lower, display: contraction, rank: 80, cost: 0.16, isContraction: true)
        }
        if let rank = TypingUncensoredLexicon.rank(of: raw) {
            let cost = 0.08 + min(0.55, Double(rank) / 2_800.0)
            return ResolvedPart(lower: raw, display: raw, rank: rank, cost: cost, isContraction: false)
        }
        if let personalLM, personalLM.unigramCount(of: raw) >= 3 {
            return ResolvedPart(lower: raw, display: raw, rank: 400, cost: 0.28, isContraction: false)
        }
        return nil
    }
}
