import Foundation

/// Joins independently transcribed speech chunks (e.g. `QuietSplit` 14 s Parakeet segments or restarted
/// Apple Speech utterances) without introducing spurious mid-sentence capitals.
///
/// ASR models transcribe each piece as a standalone utterance and capitalize its first word even when
/// the cut landed mid-sentence (`"...all of that is fixed now, so"` + `"Feel free to just give him a ring."`).
enum TranscriptChunkJoiner {
    private static let preservedCapitalizedWords: Set<String> = [
        "i",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
    ]

    private static let closingWrappers: Set<Character> = [
        "\"", "'", "\u{201D}", "\u{2019}", ")", "]", "}", "\u{00BB}"
    ]

    private static let sentenceEnders: Set<Character> = [
        ".", "!", "?", ":", "\n", "\u{2026}"
    ]

    private static let attachedLeadingPunctuation: Set<Character> = [
        ",", ".", "!", "?", ";", ":", ")", "]", "}"
    ]

    static func join(_ pieces: [String]) -> String {
        var result = ""
        for rawPiece in pieces {
            let trimmed = rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            let adjusted = endsSentence(result) ? trimmed : lowercasingContinuationLead(of: trimmed)
            if let first = adjusted.first, attachedLeadingPunctuation.contains(first) {
                result += adjusted
            } else {
                result += " " + adjusted
            }
        }
        return result
    }

    private static func endsSentence(_ text: String) -> Bool {
        var index = text.endIndex
        while index > text.startIndex {
            index = text.index(before: index)
            let ch = text[index]
            if ch.isWhitespace || closingWrappers.contains(ch) {
                continue
            }
            return sentenceEnders.contains(ch)
        }
        return true
    }

    private static func lowercasingContinuationLead(of text: String) -> String {
        guard let first = text.first, first.isUppercase else { return text }
        let wordEnd = text.firstIndex { !$0.isLetter && $0 != "'" && $0 != "\u{2019}" } ?? text.endIndex
        let leadingWord = text[text.startIndex..<wordEnd]
        guard !leadingWord.isEmpty else { return text }

        // Keep single-letter "I" and its contractions ("I'm", "I'll", "I've", "I'd").
        if leadingWord == "I"
            || leadingWord.hasPrefix("I'")
            || leadingWord.hasPrefix("I\u{2019}") {
            return text
        }
        // Keep acronyms and mixed-case brands ("API", "USA", "OK", "MacBook", "ChatGPT").
        if leadingWord.dropFirst().contains(where: \.isUppercase) {
            return text
        }
        // Keep weekdays and months.
        if preservedCapitalizedWords.contains(leadingWord.lowercased()) {
            return text
        }
        let nextIndex = text.index(after: text.startIndex)
        return first.lowercased() + text[nextIndex...]
    }
}
