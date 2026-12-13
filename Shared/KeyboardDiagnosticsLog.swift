import Foundation
import os

/// A durable, bounded record of keyboard dictation state transitions.
///
/// The keyboard extension had no logging of any kind, so a stranded session
/// left no trace: the only diagnostic available was a screenshot, and the cause
/// had to be inferred from source. This records what actually happened, in
/// order, and survives the extension being killed -- which iOS does often.
///
/// Two sinks:
/// - `os_log`, for a tethered device (Console.app, `log stream`). Free, nothing
///   stored.
/// - a capped file in the app group, so a failure on a TestFlight build can be
///   read after the fact rather than reproduced live.
///
/// **Never record transcript text.** Phases, identifiers, and timings only. A
/// diagnostics buffer full of what people dictated is a liability the moment a
/// tester pastes it into a chat.
///
/// With "Ship diagnostics" on, the app uploads this file to the user's own server, line by line, through an
/// allowlist (`DiagnosticsVocabulary`). A new event name has to be added there or it is never uploaded, and the
/// file format is owned by `DiagnosticsLogFormat`, which the uploader reads back.
enum KeyboardDiagnosticsLog {
    /// Roughly a few dictation sessions' worth of history -- enough to see how a
    /// session got into a bad state, small enough to stay cheap to rewrite.
    static let entryLimit = 600

    /// Tests read what was recorded without touching the app group container.
    nonisolated(unsafe) static var captureForTesting: (@Sendable (String, [String: String]) -> Void)?

    @TaskLocal static var captureRequestID: String?
    @TaskLocal static var intentInvocationID: String?

    private static let logger = Logger(
        subsystem: MuesliAppConstants.appGroupIdentifier,
        category: "keyboard-lifecycle"
    )

    private static let fileName = "keyboard-diagnostics.log"
    private static let queue = DispatchQueue(label: "com.samuelreed.muesli.keyboard-diagnostics")

    /// Records one transition. `detail` values are truncated and must never
    /// carry user content.
    static func record(
        _ event: String,
        _ detail: [String: String] = [:],
        process: String = ProcessInfo.processInfo.processName,
        at date: Date = .now
    ) {
        var detail = detail
        if let captureRequestID { detail["capture_request"] = captureRequestID }
        if let intentInvocationID { detail["intent_invocation"] = intentInvocationID }
        captureForTesting?(event, detail)
        let rendered = DiagnosticsLogFormat.renderDetail(detail)

        logger.debug("\(event, privacy: .public) \(rendered, privacy: .public)")

        let line = DiagnosticsLogFormat.line(date: date, process: process, event: event, detail: detail)
        queue.async { append(line: line) }
    }

    /// Records one of the stop-to-save events built by `DiagnosticsEvents`.
    static func record(_ record: DiagnosticsRecord) {
        self.record(record.name, record.fields)
    }

    struct FileFingerprint: Equatable, Sendable {
        let size: UInt64
        let modifiedAt: Date
    }

    /// Cheap metadata check (single `stat`, zero file read) so background shippers skip scanning unchanged logs.
    static func fileFingerprint() -> FileFingerprint? {
        guard let url = fileURL(),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modifiedAt = values.contentModificationDate else {
            return nil
        }
        return FileFingerprint(size: UInt64(max(0, size)), modifiedAt: modifiedAt)
    }

    /// The buffer as text, oldest first, for export or a debug screen.
    static func exportText() -> String {
        queue.sync {
            guard let url = fileURL(),
                  let contents = try? String(contentsOf: url, encoding: .utf8) else {
                return ""
            }
            return contents
        }
    }

    /// Keeps the newest whole lines whose UTF-8 size fits in `maxBytes`, in
    /// their original order, and notes how many older lines were left out.
    /// Copies across devices (Universal Clipboard) have been cut at 64 KiB,
    /// which dropped the newest entries -- the ones that matter -- from an
    /// oldest-first log.
    static func newestLines(of text: String, fittingIn maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        // Room for the note at its longest (every line omitted).
        let noteBudget = "(\(lines.count) older entries omitted)\n".utf8.count
        var kept: [Substring] = []
        var used = 0
        for line in lines.reversed() {
            let size = line.utf8.count + 1
            guard used + size <= max(maxBytes - noteBudget, 0) else { break }
            kept.append(line)
            used += size
        }
        let omitted = lines.count - kept.count
        let trimmed = "(\(omitted) older entries omitted)\n" + kept.reversed().joined(separator: "\n") + "\n"
        // Never exceed the budget, even when it is too small for the note.
        return trimmed.utf8.count <= maxBytes ? trimmed : ""
    }

    static func clear() {
        queue.sync {
            guard let url = fileURL() else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Storage

    private static func fileURL() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: MuesliAppConstants.appGroupIdentifier)?
            .appendingPathComponent(fileName)
    }

    /// Appends, then trims to the newest `entryLimit` lines. Rewriting a
    /// bounded file is cheaper than the bookkeeping needed to avoid it, and
    /// this runs off the main thread.
    ///
    /// The app, the keyboard and the intents each have their own `queue`, so this read-modify-write is not
    /// serialized across processes and one can overwrite the other's newest line (known limit). A cross-process
    /// `flock` would fix that, but holding a file lock in the app-group container across a suspension is a known
    /// 0xdead10cc kill, so it is deliberately not used.
    private static func append(line: String) {
        guard let url = fileURL() else { return }
        var lines = (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init) ?? []

        lines.append(line)
        if lines.count > entryLimit {
            lines.removeFirst(lines.count - entryLimit)
        }

        // Written without file protection so the extension can still record
        // while the device is locked -- the exact window where dictation
        // failures have been hardest to explain. Safe because the contents are
        // phases and identifiers, never user content.
        try? (lines.joined(separator: "\n") + "\n").write(
            to: url,
            atomically: true,
            encoding: .utf8
        )
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.none],
            ofItemAtPath: url.path
        )
        #if DEBUG
        // A development-only mirror lets tethered diagnostics use the app's
        // container without attaching a debugger or reading recorded content.
        if Bundle.main.bundleIdentifier == "com.samuelreed.muesli.ios.dev",
           let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let mirror = cache.appendingPathComponent(fileName)
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: mirror, options: .atomic)
        }
        #endif
    }
}
