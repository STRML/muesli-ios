import Foundation

/// Joins Apple Speech results into one transcript for the whole recording.
///
/// On-device dictation ends an utterance after a pause and starts the next
/// result from empty, so `bestTranscription` only ever holds the latest
/// utterance. Utterances are committed when Speech marks one finished
/// (`speechRecognitionMetadata`) or when a result starts later in the audio
/// than the one before it.
struct SpeechTranscriptAccumulator: Equatable, Sendable {
    /// Corrections of one utterance keep its start time; a new utterance
    /// starts at least this much later.
    static let restartThreshold: TimeInterval = 0.5

    private struct Utterance: Equatable, Sendable {
        var text: String
        var start: TimeInterval?
    }

    private var committed: [Utterance] = []
    private var current = Utterance(text: "", start: nil)

    var text: String {
        (committed + [current])
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// - Parameters:
    ///   - start: timestamp of the result's first segment, if any.
    ///   - endsUtterance: Speech attached utterance metadata to this result.
    mutating func apply(_ result: String, start: TimeInterval?, endsUtterance: Bool) {
        let next = Utterance(text: result.trimmingCharacters(in: .whitespacesAndNewlines), start: start)
        if let first = committed.first, Self.sameStart(start, first.start),
           Self.extends(next.text, committed.map(\.text).joined(separator: " ")) {
            // Speech did not restart: this result covers the whole recording.
            committed = []
        } else if current.text.isEmpty, let last = committed.last, Self.sameStart(start, last.start),
                  Self.extends(next.text, last.text) {
            // A repeat of the utterance just committed (for example the final
            // result after endAudio()): replace it instead of adding it twice.
            committed.removeLast()
        } else if !current.text.isEmpty, !Self.sameStart(start, current.start) {
            commitCurrent()
        }
        if !next.text.isEmpty || current.text.isEmpty { current = next }
        if endsUtterance { commitCurrent() }
    }

    /// Commits whatever is currently open so a restarted recognition task appends after it.
    mutating func commitOpenUtterance() {
        commitCurrent()
    }

    private mutating func commitCurrent() {
        if !current.text.isEmpty { committed.append(current) }
        current = Utterance(text: "", start: nil)
    }

    /// Results without timing are treated as revisions of the same utterance.
    private static func sameStart(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> Bool {
        guard let lhs, let rhs else { return true }
        return abs(lhs - rhs) <= restartThreshold
    }

    /// True when `next` repeats or continues `committed`. A shorter result
    /// ("A" after "Another idea.") is the start of a new utterance, never a
    /// revision, so it must not replace the committed text.
    private static func extends(_ next: String, _ committed: String) -> Bool {
        let next = words(next), committed = words(committed)
        guard !next.isEmpty, !committed.isEmpty else { return false }
        return next.starts(with: committed)
    }

    /// Lowercased runs of letters and digits. Splitting at punctuation as
    /// well as spaces keeps sentence boundaries in languages written without
    /// spaces ("你好。世界。" is ["你好", "世界"]).
    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }
}
