import Foundation
import UIKit

/// The host text field as live typing writes to it. The keyboard wraps `UITextDocumentProxy`; tests use fakes.
@MainActor
protocol LiveTypingHost: AnyObject {
    /// `setMarkedText(_:selectedRange:)` with the cursor at the end of the text.
    func setMarkedText(_ text: String)
    func unmarkText()
    func deleteBackward()
    func insertText(_ text: String)
    func snapshot() -> LiveTypingSnapshot
}

/// `UITextDocumentProxy` as a live typing host.
///
/// `setMarkedText(_:selectedRange:)` and `unmarkText()` are declared on `UITextDocumentProxy` in
/// `UIInputViewController.h` (iOS 13.0, so no availability check at this app's iOS 17 floor). The documentation
/// there: "Setting marked text either replaces the existing marked text or, if none is present, inserts it in place
/// of the current input location." `selectedRange` is relative to the marked text and counts UTF-16 units.
@MainActor
final class ProxyLiveTypingHost: LiveTypingHost {
    private let proxy: @MainActor () -> UITextDocumentProxy?

    init(proxy: @escaping @MainActor () -> UITextDocumentProxy?) {
        self.proxy = proxy
    }

    func setMarkedText(_ text: String) {
        proxy()?.setMarkedText(text, selectedRange: LiveTypingText.markedSelection(for: text))
    }

    func unmarkText() {
        proxy()?.unmarkText()
    }

    func deleteBackward() {
        proxy()?.deleteBackward()
    }

    func insertText(_ text: String) {
        proxy()?.insertText(text)
    }

    func snapshot() -> LiveTypingSnapshot {
        guard let proxy = proxy() else { return LiveTypingSnapshot() }
        return LiveTypingSnapshot(
            before: proxy.documentContextBeforeInput ?? "",
            after: proxy.documentContextAfterInput ?? "",
            selection: proxy.selectedText ?? "",
            // Not `proxy.documentIdentifier`: that getter traps while the host has no document yet.
            documentID: TypingDocumentIdentity.read(from: proxy as AnyObject)
        )
    }
}

/// Time for live typing: a clock and timers, injected so tests control both.
struct LiveTypingScheduler {
    var now: @MainActor () -> TimeInterval
    /// Runs `action` on the main actor after `delay`; the returned closure cancels it.
    var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    static let system = LiveTypingScheduler(
        now: { ProcessInfo.processInfo.systemUptime },
        schedule: { delay, action in
            let task = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                action()
            }
            return { task.cancel() }
        }
    )
}

/// Performs a `LiveTypingSession`'s decisions on the host field, on the main actor and never from a background
/// queue, and feeds it what the field looks like afterwards.
@MainActor
final class KeyboardLiveTyper {
    /// How long a marked write may take to show in the proxy's context before the host is called unsupported.
    static let probeTimeout: TimeInterval = 0.50
    /// How soon after a write the keyboard looks again, and how old a write must be before a mismatch counts: the
    /// proxy is an out-of-process snapshot and can still show the text from before the write.
    static let settleDelay: TimeInterval = 0.18
    /// How often the probe looks while it waits for the host to answer.
    static let probePoll: TimeInterval = 0.04

    var host: LiveTypingHost?
    var isEnabled = true
    /// Called whenever `isWritingToField` or session phase transitions, so UI state stays reactive.
    var onStateChange: (@MainActor () -> Void)?

    private let scheduler: LiveTypingScheduler
    private(set) var session: LiveTypingSession? {
        didSet { onStateChange?() }
    }
    private var throttle = LiveTypingThrottle()
    private var lastWriteAt = -TimeInterval.infinity
    private var lastUpdatedAt: Date?
    private var cancelFlush: (() -> Void)?
    private var cancelProbePoll: (() -> Void)?
    private var cancelProbeTimeout: (() -> Void)?
    private var cancelRecheck: (() -> Void)?

    init(scheduler: LiveTypingScheduler = .system) {
        self.scheduler = scheduler
    }

    var sessionRequestID: UUID? { session?.requestID }

    /// The words are being typed into the field itself, so a second copy of them in the strip is redundant.
    var isWritingToField: Bool { session?.writesToHost == true }

    private enum DocumentVerdict {
        case verified
        case unsupported
    }

    /// Per-document verdicts on marked-text support (capped LRU so a long session stays bounded).
    private var documentVerdicts: [UUID: DocumentVerdict] = [:]
    private var documentVerdictOrder: [UUID] = []
    /// Transient `.noChange` probe timeouts must happen twice before blacklisting a document so a single
    /// startup/focus IPC hiccup never kills live typing for the rest of the session.
    private var consecutiveNoChangeCounts: [UUID: Int] = [:]
    private var recordedFailureRequestID: UUID?
    private static let documentVerdictLimit = 64

    // MARK: Streaming words

    /// The newest partial of a dictation. Only a keyboard with a host to write to ever starts a session.
    func receive(partial text: String, requestID: UUID, updatedAt: Date, isRewrite: Bool) {
        guard let host else { return }
        if session?.requestID != requestID {
            endSessionForNewRequest()
            lastUpdatedAt = nil
            let base = host.snapshot()
            let documentID = base.documentID
            let verdict = documentID.flatMap { documentVerdicts[$0] }
            session = LiveTypingSession(
                requestID: requestID,
                base: base,
                isEnabled: isEnabled && verdict != .unsupported,
                hasHost: true,
                isRewrite: isRewrite,
                skipProbe: verdict == .verified
            )
        }
        // An older update must never overwrite a newer one.
        if let lastUpdatedAt, updatedAt < lastUpdatedAt { return }
        lastUpdatedAt = updatedAt
        let trimmed = LiveTypingText.trimmedPartial(text)
        guard !trimmed.isEmpty, session?.acceptsPartials == true else { return }
        switch throttle.offer(trimmed, now: scheduler.now()) {
        case .applyNow(let next): apply(next)
        case .waitUntil(let time): scheduleFlush(at: time)
        case .none: break
        }
    }

    private func scheduleFlush(at time: TimeInterval) {
        guard cancelFlush == nil else { return }
        cancelFlush = scheduler.schedule(max(0, time - scheduler.now())) { [weak self] in
            guard let self else { return }
            self.cancelFlush = nil
            if let next = self.throttle.takePending(now: self.scheduler.now()) { self.apply(next) }
        }
    }

    private func apply(_ text: String) {
        guard session != nil else { return }
        perform(session?.partial(text) ?? [])
    }

    // MARK: Watching the field

    /// The host reported a change (`textDidChange`, `selectionDidChange`). A probe takes the host's answer at once
    /// rather than waiting out its poll, which is what makes the first dictation in a field feel immediate.
    func hostDidChange() {
        guard session?.writesToHost == true else { return }
        observe(forced: false)
    }

    private func observe(forced: Bool) {
        guard let host, session != nil else { return }
        let settled = scheduler.now() - lastWriteAt >= Self.settleDelay
        perform(session?.observed(host.snapshot(), forced: forced, settled: settled) ?? [])
        rememberSessionVerdict()
        if !forced, session?.isProbing == true, cancelProbePoll == nil {
            scheduleNextProbePoll()
        } else if !forced, session?.phase == .live, !settled {
            scheduleRecheck()
        }
    }

    /// What the last look at the field proved: that it takes marked words, or that it cannot.
    private func rememberSessionVerdict() {
        guard let session, let documentID = session.documentID else { return }
        if session.fieldCannotTakeLiveWords {
            guard recordedFailureRequestID != session.requestID else { return }
            recordedFailureRequestID = session.requestID
            if session.fieldFailureReason == .noChange {
                let count = (consecutiveNoChangeCounts[documentID] ?? 0) + 1
                consecutiveNoChangeCounts[documentID] = count
                if count >= 2 {
                    recordVerdict(.unsupported, for: documentID)
                }
            } else {
                consecutiveNoChangeCounts.removeValue(forKey: documentID)
                recordVerdict(.unsupported, for: documentID)
            }
        } else if session.phase == .live {
            consecutiveNoChangeCounts.removeValue(forKey: documentID)
            if documentVerdicts[documentID] != .verified {
                recordVerdict(.verified, for: documentID)
            }
        }
    }

    private func scheduleRecheck() {
        cancelRecheck?()
        let wait = max(0.02, lastWriteAt + Self.settleDelay - scheduler.now())
        cancelRecheck = scheduler.schedule(wait) { [weak self] in
            self?.cancelRecheck = nil
            self?.observe(forced: false)
        }
    }

    private func scheduleNextProbePoll() {
        cancelProbePoll?()
        cancelProbePoll = scheduler.schedule(Self.probePoll) { [weak self] in
            self?.cancelProbePoll = nil
            self?.observe(forced: false)
        }
    }

    private func scheduleProbeChecks() {
        scheduleNextProbePoll()
        cancelProbeTimeout?()
        cancelProbeTimeout = scheduler.schedule(Self.probeTimeout) { [weak self] in
            self?.cancelProbeTimeout = nil
            self?.observe(forced: true)
        }
    }

    // MARK: Ending

    /// The final text. Returns what the keyboard still has to do with it.
    func final(_ text: String, requestID: UUID) -> LiveTypingFinal.Outcome {
        guard session?.requestID == requestID else { return .insertPlain(text) }
        stopStreaming()
        guard let result = session?.final(text, snapshot: hostSnapshot) else { return .insertPlain(text) }
        perform(result.commands)
        rememberSessionVerdict()
        return result.outcome
    }

    /// Backspace during a live dictation: the last dictated word comes out and the dictation goes on. False when
    /// there is nothing of the dictation to take a word from; the caller then edits the field as for any key.
    func deleteLastDictatedWord() -> Bool {
        // The first words are marked but not yet confirmed in the field (a quarter second at most). A backspace
        // now would delete the user's own text and end live typing, so it waits out the probe as a no-op.
        if session?.isProbing == true { return true }
        guard let commands = session?.deleteLastWord() else { return false }
        perform(commands)
        return true
    }

    /// Something is about to edit the field, or the keyboard is going away.
    func yield(_ reason: LiveTypingOff) {
        guard session != nil else { return }
        stopStreaming()
        perform(session?.yield(reason) ?? [])
    }

    /// The user cancelled this dictation.
    func cancel(requestID: UUID) {
        guard session?.requestID == requestID else { return }
        stopStreaming()
        perform(session?.cancel(snapshot: hostSnapshot) ?? [])
    }

    /// The dictation ended with no text for the keyboard to insert: the words stay as plain text.
    func endWithoutResult(requestID: UUID) {
        guard session?.requestID == requestID else { return }
        stopStreaming()
        perform(session?.endWithoutResult() ?? [])
    }

    private func endSessionForNewRequest() {
        stopStreaming()
        if session != nil { perform(session?.endWithoutResult() ?? []) }
        session = nil
    }

    /// A new dictation starts: anything left from the last one is kept as plain text, and its state forgotten.
    func reset() {
        endSessionForNewRequest()
        lastUpdatedAt = nil
    }

    private func recordVerdict(_ verdict: DocumentVerdict, for documentID: UUID) {
        documentVerdicts[documentID] = verdict
        documentVerdictOrder.removeAll { $0 == documentID }
        documentVerdictOrder.append(documentID)
        if documentVerdictOrder.count > Self.documentVerdictLimit {
            documentVerdicts.removeValue(forKey: documentVerdictOrder.removeFirst())
        }
    }

    /// Cancels every timer and forgets the throttled text, so nothing more is written for the session.
    private func stopStreaming() {
        for cancel in [cancelFlush, cancelProbePoll, cancelProbeTimeout, cancelRecheck] { cancel?() }
        cancelFlush = nil
        cancelProbePoll = nil
        cancelProbeTimeout = nil
        cancelRecheck = nil
        throttle.reset()
    }

    private var hostSnapshot: LiveTypingSnapshot { host?.snapshot() ?? LiveTypingSnapshot() }

    // MARK: Performing commands

    private func perform(_ commands: [LiveTypingCommand]) {
        guard !commands.isEmpty else { return }
        var wrote = false
        for command in commands {
            switch command {
            case .setMarked(let text):
                host?.setMarkedText(text)
                wrote = true
            case .unmark:
                host?.unmarkText()
                wrote = true
            case .clearMarked:
                host?.setMarkedText("")
                host?.unmarkText()
                wrote = true
            case .deleteBackward(let count):
                for _ in 0..<count { host?.deleteBackward() }
                wrote = true
            case .insert(let text):
                host?.insertText(text)
                wrote = true
            case .log(let event, let reason):
                KeyboardDiagnosticsLog.record(event, ["reason": reason])
            }
        }
        if wrote { lastWriteAt = scheduler.now() }
        guard let session else { return }
        if session.isProbing {
            scheduleProbeChecks()
        } else if session.phase == .live, wrote {
            scheduleRecheck()
        } else if !session.writesToHost {
            cancelProbePoll?(); cancelProbeTimeout?(); cancelRecheck?()
            cancelProbePoll = nil; cancelProbeTimeout = nil; cancelRecheck = nil
        }
    }
}
