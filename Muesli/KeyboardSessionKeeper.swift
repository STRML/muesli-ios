import Accelerate
import AVFoundation
import Foundation
import os

final class KeyboardSessionKeeper: @unchecked Sendable {
    struct SegmentResult: Sendable {
        let audioURL: URL
        let finalCheckpoint: MeetingAudioChunk?
        let writerFailure: CheckpointingAudioWriterFailure?
    }

    private final class ConverterInputState: @unchecked Sendable {
        var didProvideInput = false
    }

    private struct FileState {
        var activeFile: AVAudioFile?
        var checkpointWriter: CheckpointingAudioWriter?
        var activeURL: URL?
        var activeSegmentID: UUID?
        var latestPowerDB: Float = -160
        var segmentFrames: AVAudioFramePosition = 0
        var lastInputBufferAt: Date?
        var lastInputActivityNotifiedAt = Date.distantPast
        var isFinishingSegment = false
        /// The live preview's feed: each 16 kHz mono buffer written to the segment, on the audio thread.
        var segmentAudioHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    }

    private struct PendingFileWrite: @unchecked Sendable {
        let segmentID: UUID
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        let frameCount: Int
    }

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let readinessLock = NSLock()
    private var readinessWaiters: [CheckedContinuation<Void, Never>] = []
    private let fileWriteQueue = DispatchQueue(label: "com.muesli.keyboardSessionKeeper.fileWrite")
    private var state = FileState()
    private var converter: AVAudioConverter?
    private var isEngineRunning = false
    private var isStarting = false
    private var startupGeneration = UUID()
    private var tapInstalled = false
    private var inputActivityHandler: (@Sendable (_ powerDB: Float, _ isCapturing: Bool) -> Void)?
    var onRecordingFailure: (@Sendable (CheckpointingAudioWriterFailure) -> Void)?

    private static let sampleRate: Double = 16_000
    /// 4096 frames (~85 ms at 48 kHz) halves background audio-thread wakeups vs 2048 while keeping latency imperceptible.
    static let bufferSize: AVAudioFrameCount = 4_096
    /// Standby activity refresh cadence: aligned with `KeyboardRuntimeStatusPublishPolicy.refreshInterval` (5 s)
    /// so background standby stops waking the MainActor 10x unnecessarily every 0.5 s.
    static let standbyActivityInterval: TimeInterval = 4.5

    static func discardAudioTap(_ buffer: AVAudioPCMBuffer, when _: AVAudioTime) {
        _ = buffer.frameLength
    }

    var isRunning: Bool {
        lock.lock()
        let shouldBeRunning = isEngineRunning
        lock.unlock()
        return shouldBeRunning && engine.isRunning
    }

    var canAcceptStartCommand: Bool {
        lock.lock()
        let shouldBeRunning = isEngineRunning
        let hasTap = tapInstalled
        lock.unlock()

        return shouldBeRunning && hasTap && engine.isRunning
    }

    var isRecordingSegment: Bool {
        lock.lock()
        let recording = state.activeFile != nil || state.checkpointWriter != nil
        lock.unlock()
        return recording
    }

    @MainActor
    func start(requestPermission: @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() }) async throws {
        guard let generation = beginStartingIfNeeded() else {
            return
        }

        let granted = await requestPermission()
        // Mic-off can run while the permission prompt is suspended. A late
        // answer must not activate audio, nor clean up a newer startup.
        guard isCurrentStartup(generation) else { throw CancellationError() }
        guard granted else {
            setEngineStarting(false)
            throw AudioRecorder.RecordingError.microphonePermissionDenied
        }

        do {
            // Standby captures real keyboard dictation segments, so it must honor the selected route.
            _ = try AudioInputRouteManager.configureForRecording(stage: "keyboard session")
            KeyboardDiagnosticsLog.record("keyboardMic.startStep", ["step": "prepare"])
            prepareForStart()

            let targetFormat = try Self.makeTargetFormat()
            do {
                try startEngine(targetFormat: targetFormat, inputOnly: true)
            } catch let error as NSError where Self.isFormatNotSupported(error) {
                // A Bluetooth hands-free route (a car, for one) shares one device for input and output,
                // and the engine refuses to run it with the output half switched off.
                KeyboardDiagnosticsLog.record("keyboardMic.retryWithOutput", [
                    "domain": error.domain, "code": String(error.code)
                ])
                prepareForStart()
                try startEngine(targetFormat: targetFormat, inputOnly: false)
            }

            setEngineRunning(true)
            KeyboardDiagnosticsLog.record("keyboardMic.started")
        } catch {
            let nsError = error as NSError
            KeyboardDiagnosticsLog.record("keyboardMic.startFailed", ["domain": nsError.domain, "code": String(nsError.code)])
            cleanupAfterFailedStart()
            if error is AudioRecorder.RecordingError {
                throw error
            }
            throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session")
        }
    }

    /// kAudioUnitErr_FormatNotSupported, what AVAudioEngine reports when the route cannot run input-only.
    nonisolated static func isFormatNotSupported(_ error: NSError) -> Bool {
        error.domain == "com.apple.coreaudio.avfaudio" && error.code == -10868
    }

    @MainActor
    private func startEngine(targetFormat: AVAudioFormat, inputOnly: Bool) throws {
        let inputNode = engine.inputNode
        // Standby does not play audio, so the output half stays off unless the route needs it.
        inputNode.auAudioUnit.isOutputEnabled = !inputOnly
        let inputFormat = inputNode.outputFormat(forBus: 0)
        converter = Self.requiresConversion(from: inputFormat, to: targetFormat)
            ? AVAudioConverter(from: inputFormat, to: targetFormat)
            : nil

        KeyboardDiagnosticsLog.record("keyboardMic.startStep", ["step": "inputTap"])
        inputNode.installTap(onBus: 0, bufferSize: Self.bufferSize, format: nil,
                             block: makeInputTap(targetFormat: targetFormat))
        setTapInstalled(true)
        KeyboardDiagnosticsLog.record("keyboardMic.startStep", ["step": "enginePrepare"])
        engine.prepare()
        let unit = inputNode.auAudioUnit
        KeyboardDiagnosticsLog.record("keyboardMic.ioConfiguration", [
            "input_enabled": String(unit.isInputEnabled),
            "output_enabled": String(unit.isOutputEnabled),
            "input_sample_rate": String(inputFormat.sampleRate)
        ])
        guard unit.isInputEnabled && unit.isOutputEnabled == !inputOnly else {
            throw AudioRecorder.RecordingError.startFailed(stage: "keyboard input configuration")
        }
        KeyboardDiagnosticsLog.record("keyboardMic.startStep", ["step": "engineStart"])
        try engine.start()
    }

    func setInputActivityHandler(
        _ handler: (@Sendable (_ powerDB: Float, _ isCapturing: Bool) -> Void)?
    ) {
        lock.lock()
        inputActivityHandler = handler
        lock.unlock()
    }

    // Construct the Objective-C audio block outside the main-actor startup
    // method. Otherwise Swift 6 inserts an executor assertion that traps when
    // AVAudioEngine invokes it on RealtimeMessenger.mServiceQueue.
    private nonisolated func makeInputTap(targetFormat: AVAudioFormat) -> AVAudioNodeTapBlock {
        { [weak self] buffer, _ in
            self?.handle(buffer: buffer, targetFormat: targetFormat)
        }
    }

    func beginSegment(
        outputURL: URL,
        checkpointDirectory: URL? = nil,
        onAudioBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)? = nil
    ) throws {
        guard isRunning else {
            throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session inactive")
        }

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = try Self.makeTargetFormat()
        let file = try checkpointDirectory == nil
            ? AVAudioFile(forWriting: outputURL, settings: format.settings)
            : nil
        let writer = try checkpointDirectory.map {
            try CheckpointingAudioWriter(
                continuousAudioURL: outputURL,
                checkpointDirectory: $0,
                format: format
            )
        }
        writer?.onFailure = { [weak self] failure in
            self?.onRecordingFailure?(failure)
        }
        let segmentID = UUID()

        lock.lock()
        state.activeFile = file
        state.checkpointWriter = writer
        state.activeURL = outputURL
        state.activeSegmentID = segmentID
        state.segmentFrames = 0
        state.isFinishingSegment = false
        state.segmentAudioHandler = onAudioBuffer
        lock.unlock()
    }

    @discardableResult
    func finishSegment() throws -> SegmentResult {
        lock.lock()
        state.isFinishingSegment = true
        state.segmentAudioHandler = nil
        let url = state.activeURL
        let segmentID = state.activeSegmentID
        let writer = state.checkpointWriter
        lock.unlock()

        if segmentID != nil, writer == nil {
            fileWriteQueue.sync {}
        }

        let writerResult = writer?.finish()

        lock.lock()
        let frameCount = segmentID == state.activeSegmentID ? state.segmentFrames : 0
        state.activeFile = nil
        state.checkpointWriter = nil
        state.activeURL = nil
        state.activeSegmentID = nil
        state.segmentFrames = 0
        state.isFinishingSegment = false
        lock.unlock()

        let recordedFrames = writerResult?.totalFrames ?? frameCount
        guard let url, recordedFrames > 0 else {
            throw AudioRecorder.RecordingError.noRecording
        }
        return SegmentResult(
            audioURL: url,
            finalCheckpoint: writerResult?.finalCheckpoint,
            writerFailure: writerResult?.failure
        )
    }

    func rotateSegmentCheckpoint() -> MeetingAudioChunk? {
        lock.lock()
        let writer = state.checkpointWriter
        lock.unlock()
        return writer?.rotateCheckpoint()
    }

    func cancelSegment() {
        lock.lock()
        state.isFinishingSegment = true
        state.segmentAudioHandler = nil
        let url = state.activeURL
        let segmentID = state.activeSegmentID
        let writer = state.checkpointWriter
        lock.unlock()

        if segmentID != nil, writer == nil {
            fileWriteQueue.sync {}
        }
        writer?.cancel()

        lock.lock()
        state.activeFile = nil
        state.checkpointWriter = nil
        state.activeURL = nil
        state.activeSegmentID = nil
        state.segmentFrames = 0
        state.isFinishingSegment = false
        lock.unlock()

        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func stop(deactivateSession: Bool = true) {
        cancelSegment()
        if isTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            setTapInstalled(false)
        }
        engine.stop()
        converter = nil

        lock.lock()
        isStarting = false
        startupGeneration = UUID()
        isEngineRunning = false
        state.latestPowerDB = -160
        state.lastInputBufferAt = nil
        lock.unlock()
        signalReadiness()

        if deactivateSession {
            AudioInputRouteManager.deactivate()
        }
    }

    func currentPower() -> Float {
        lock.lock()
        let value = state.latestPowerDB
        lock.unlock()
        return value
    }

    /// Waits until the engine accepts a start command or `timeout` elapses.
    func waitUntilCanAcceptStartCommand(timeout: TimeInterval = 1.5) async -> Bool {
        if canAcceptStartCommand { return true }
        let becameReady = await withTaskGroup(of: Bool.self) { group in
            group.addTask { [self] in
                await awaitReadinessSignal()
                return canAcceptStartCommand
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        return becameReady && canAcceptStartCommand
    }

    private func awaitReadinessSignal() async {
        while !canAcceptStartCommand, !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    readinessLock.lock()
                    if canAcceptStartCommand || Task.isCancelled {
                        readinessLock.unlock()
                        continuation.resume()
                        return
                    }
                    readinessWaiters.append(continuation)
                    readinessLock.unlock()
                }
            } onCancel: { [self] in
                signalReadiness()
            }
        }
    }

    private func signalReadiness() {
        readinessLock.lock()
        let waiters = readinessWaiters
        readinessWaiters.removeAll()
        readinessLock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    private func handle(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        let now = Date()
        let handler: (@Sendable (_ powerDB: Float, _ isCapturing: Bool) -> Void)?
        let shouldNotifyActivity: Bool
        let file: AVAudioFile?
        let checkpointWriter: CheckpointingAudioWriter?
        let segmentID: UUID?

        lock.lock()
        if let activeFile = state.activeFile,
           let activeSegmentID = state.activeSegmentID,
           !state.isFinishingSegment
        {
            file = activeFile
            segmentID = activeSegmentID
            checkpointWriter = state.checkpointWriter
        } else if let activeSegmentID = state.activeSegmentID,
                  let writer = state.checkpointWriter,
                  !state.isFinishingSegment {
            file = nil
            segmentID = activeSegmentID
            checkpointWriter = writer
        } else {
            file = nil
            segmentID = nil
            checkpointWriter = nil
        }
        let isCapturing = file != nil || checkpointWriter != nil
        state.lastInputBufferAt = now
        if !isCapturing {
            // Standby never reads powerDB: skip DSP completely (0 FLOPs) and wake MainActor only at standby cadence.
            shouldNotifyActivity = now.timeIntervalSince(state.lastInputActivityNotifiedAt) >= Self.standbyActivityInterval
            if shouldNotifyActivity {
                state.lastInputActivityNotifiedAt = now
            }
            handler = shouldNotifyActivity ? inputActivityHandler : nil
        } else {
            shouldNotifyActivity = false
            handler = nil
        }
        lock.unlock()

        if isCapturing {
            let powerDB = Self.powerDB(for: buffer)
            lock.lock()
            state.latestPowerDB = powerDB
            lock.unlock()
        }

        if let segmentID,
           let monoBuffer = convert(buffer: buffer, targetFormat: targetFormat)
        {
            let frameCount = Int(monoBuffer.frameLength)
            if frameCount > 0 {
                lock.lock()
                let shouldWrite = state.activeSegmentID == segmentID && !state.isFinishingSegment
                let segmentAudioHandler = shouldWrite ? state.segmentAudioHandler : nil
                lock.unlock()

                if shouldWrite {
                    if let checkpointWriter {
                        checkpointWriter.append(monoBuffer)
                    } else if let file {
                        enqueue(PendingFileWrite(
                            segmentID: segmentID,
                            file: file,
                            buffer: monoBuffer,
                            frameCount: frameCount
                        ))
                    }
                    // Each converted buffer is a fresh copy, so the preview can keep it past this callback.
                    segmentAudioHandler?(monoBuffer)
                }
            }
        }

        if shouldNotifyActivity {
            handler?(-160, false)
        }
    }

    private func enqueue(_ write: PendingFileWrite) {
        fileWriteQueue.async { [weak self] in
            do {
                try write.file.write(from: write.buffer)
                self?.recordWrittenFrames(write.frameCount, for: write.segmentID)
            } catch {
                // Preserve the live session; stop/finish will surface missing audio if writes fail.
            }
        }
    }

    private func recordWrittenFrames(_ frameCount: Int, for segmentID: UUID) {
        lock.lock()
        if state.activeSegmentID == segmentID {
            state.segmentFrames += AVAudioFramePosition(frameCount)
        }
        lock.unlock()
    }

    private func convert(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter else {
            return copy(buffer)
        }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let frameCapacity = max(1, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1)
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else { return nil }

        let inputState = ConverterInputState()
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, outStatus in
            guard !inputState.didProvideInput else {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputState.didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil else { return nil }
        return converted
    }

    private func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength

        guard let source = buffer.floatChannelData,
              let destination = copy.floatChannelData
        else {
            return nil
        }

        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        for channel in 0..<channelCount {
            destination[channel].update(from: source[channel], count: frameLength)
        }
        return copy
    }

    static func powerDB(for buffer: AVAudioPCMBuffer) -> Float {
        guard let floatData = buffer.floatChannelData?[0] else { return -160 }

        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return -160 }

        var rms: Float = 0
        vDSP_rmsqv(floatData, 1, &rms, vDSP_Length(frameCount))
        return rms > 0.000_001 ? max(-160, min(0, 20 * log10(rms))) : -160
    }

    private func cleanupAfterFailedStart() {
        if isTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            setTapInstalled(false)
        }
        engine.stop()
        converter = nil
        lock.lock()
        state = FileState()
        isStarting = false
        isEngineRunning = false
        lock.unlock()
        AudioInputRouteManager.deactivate()
    }

    private func prepareForStart() {
        if isTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            setTapInstalled(false)
        }
        engine.stop()
        converter = nil

        lock.lock()
        state.activeFile = nil
        state.activeURL = nil
        state.activeSegmentID = nil
        state.segmentFrames = 0
        state.lastInputBufferAt = nil
        state.isFinishingSegment = false
        isEngineRunning = false
        lock.unlock()
    }

    private func beginStartingIfNeeded() -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard !isStarting, !(isEngineRunning && engine.isRunning) else {
            return nil
        }
        isStarting = true
        startupGeneration = UUID()
        return startupGeneration
    }

    private func isCurrentStartup(_ generation: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStarting && startupGeneration == generation
    }

    private var isTapInstalled: Bool {
        lock.lock()
        let installed = tapInstalled
        lock.unlock()
        return installed
    }

    private func setTapInstalled(_ installed: Bool) {
        lock.lock()
        tapInstalled = installed
        lock.unlock()
        signalReadiness()
    }

    private func setEngineStarting(_ starting: Bool) {
        lock.lock()
        isStarting = starting
        lock.unlock()
    }

    private func setEngineRunning(_ running: Bool) {
        lock.lock()
        isStarting = false
        isEngineRunning = running
        lock.unlock()
        signalReadiness()
    }

    private static func makeTargetFormat() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session format")
        }
        return format
    }

    private static func requiresConversion(from inputFormat: AVAudioFormat, to targetFormat: AVAudioFormat) -> Bool {
        inputFormat.sampleRate != targetFormat.sampleRate
            || inputFormat.channelCount != targetFormat.channelCount
            || inputFormat.commonFormat != targetFormat.commonFormat
            || inputFormat.isInterleaved != targetFormat.isInterleaved
    }
}
