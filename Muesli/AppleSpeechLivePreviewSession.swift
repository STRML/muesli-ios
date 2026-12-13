import AVFoundation
import Foundation
import Speech

/// Streams on-device Apple Speech partials from live microphone buffers while the main app
/// records for a keyboard dictation. Used when neither the selected model nor a downloaded
/// Parakeet EOU preview model can stream; the selected model still produces the final text.
@MainActor
final class AppleSpeechLivePreviewSession {
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var accumulator = SpeechTranscriptAccumulator()
    private var onPartial: (@MainActor (String) -> Void)?
    private var generation = 0
    private var isRunning = false
    private var consecutiveErrors = 0
    private static let maxConsecutiveErrors = 3

    static var isAvailable: Bool {
        usableRecognizer(locale: .current) != nil
    }

    static func usableRecognizer(locale: Locale = .current) -> SFSpeechRecognizer? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return nil }
        for candidate in [locale, Locale(identifier: "en-US")] {
            if let recognizer = SFSpeechRecognizer(locale: candidate),
               recognizer.supportsOnDeviceRecognition,
               recognizer.isAvailable {
                return recognizer
            }
        }
        return nil
    }

    func start(
        locale: Locale = .current,
        onPartial: @escaping @MainActor (String) -> Void
    ) -> Bool {
        stop()
        guard let recognizer = Self.usableRecognizer(locale: locale) else { return false }
        self.recognizer = recognizer
        self.onPartial = onPartial
        accumulator = SpeechTranscriptAccumulator()
        consecutiveErrors = 0
        isRunning = true
        beginRecognitionTask(using: recognizer)
        return true
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard isRunning else { return }
        if request == nil, let recognizer {
            beginRecognitionTask(using: recognizer)
        }
        request?.append(buffer)
    }

    /// Stops streaming and returns the best transcript accumulated so far.
    @discardableResult
    func finish() -> String {
        let text = accumulator.text
        stop()
        return text
    }

    func stop() {
        isRunning = false
        generation += 1
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        onPartial = nil
    }

    private func beginRecognitionTask(using recognizer: SFSpeechRecognizer) {
        generation += 1
        let generation = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        self.request = request
        task = recognizer.recognitionTask(
            with: request,
            resultHandler: Self.makeResultHandler { [weak self] update in
                guard let self, self.isRunning, self.generation == generation else { return }
                self.handle(update)
            }
        )
    }

    private func handle(_ update: RecognitionUpdate) {
        if let text = update.text {
            consecutiveErrors = 0
            accumulator.apply(text, start: update.firstSegmentStart, endsUtterance: update.endsUtterance)
            let combined = accumulator.text
            if !combined.isEmpty {
                onPartial?(combined)
            }
            if update.isFinal {
                accumulator.commitOpenUtterance()
                restartTask()
            }
            return
        }
        if update.hadError {
            accumulator.commitOpenUtterance()
            consecutiveErrors += 1
            if consecutiveErrors >= Self.maxConsecutiveErrors {
                stop()
            } else {
                restartTask()
            }
        }
    }

    private func restartTask() {
        task?.cancel()
        task = nil
        request = nil
    }

    private struct RecognitionUpdate: Sendable {
        let text: String?
        let firstSegmentStart: TimeInterval?
        let endsUtterance: Bool
        let isFinal: Bool
        let hadError: Bool
    }

    nonisolated private static func makeResultHandler(
        deliver: @escaping @MainActor @Sendable (RecognitionUpdate) -> Void
    ) -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            let update = RecognitionUpdate(
                text: result?.bestTranscription.formattedString,
                firstSegmentStart: result?.bestTranscription.segments.first?.timestamp,
                endsUtterance: result?.speechRecognitionMetadata != nil,
                isFinal: result?.isFinal ?? false,
                hadError: error != nil
            )
            Task { @MainActor in deliver(update) }
        }
    }
}
