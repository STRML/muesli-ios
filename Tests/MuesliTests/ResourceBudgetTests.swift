import AVFoundation
import XCTest
@testable import Muesli

private final class LiveTestEventBus: CrossProcessEventStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<CrossProcessEvent>.Continuation] = [:]

    func post(_ event: CrossProcessEvent) {
        lock.lock()
        let active = Array(continuations.values)
        lock.unlock()
        for continuation in active {
            continuation.yield(event)
        }
    }

    func events() -> AsyncStream<CrossProcessEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.lock()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations.removeValue(forKey: id)
                self?.lock.unlock()
            }
        }
    }
}

/// Permanent resource-budget ratchets locking in CPU, SQLite I/O, audio standby, and lazy-load ceilings.
@MainActor
final class ResourceBudgetTests: XCTestCase {
    private var directory: URL!
    private var bus: LiveTestEventBus!
    private var store: SharedStore!

    override func setUp() async throws {
        try await super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("resource-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        bus = LiveTestEventBus()
        store = LiveAppFixture.store(directory: directory, bus: bus)
    }

    override func tearDown() async throws {
        store = nil
        bus = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    /// Ratchet: an idle keyboard on screen runs at 0 Hz (zero periodic SQLite heartbeat writes/reads),
    /// waking the heartbeat loop only when an active app-handoff dictation starts and stopping it once settled.
    func testIdleKeyboardRunsZeroPeriodicHeartbeatsAndActivatesOnlyForHandoff() async throws {
        let controller = KeyboardController(store: store, eventBus: bus)
        controller.currentFullAccess = { true }
        controller.startObservingSharedState(hasOpenAccess: true)
        defer { controller.stopObservingSharedState() }

        XCTAssertFalse(controller.needsPeriodicHeartbeat, "idle keyboard must not need a periodic heartbeat")
        XCTAssertFalse(controller.isPeriodicHeartbeatRunning, "idle keyboard must not spawn a 1 Hz SQLite loop")

        let initialLastSeen = try XCTUnwrap(try store.keyboardExtensionStatus()?.lastSeenAt)
        try await Task.sleep(for: .milliseconds(1_150))
        let afterIdleLastSeen = try XCTUnwrap(try store.keyboardExtensionStatus()?.lastSeenAt)
        XCTAssertEqual(
            afterIdleLastSeen,
            initialLastSeen,
            "idle keyboard must perform zero background SQLite visibility rewrites"
        )

        // Transitioning into an active app-handoff recording wakes the heartbeat loop immediately.
        let request = DictationRequest()
        try store.claimRequest(request)
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .recordingStarted))
        bus.post(.handoffStatusChanged)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(controller.needsPeriodicHeartbeat)
        XCTAssertTrue(controller.isPeriodicHeartbeatRunning)

        // Once the handoff finishes, the heartbeat loop returns to 0 Hz.
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .cancelled))
        bus.post(.handoffStatusChanged)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(controller.needsPeriodicHeartbeat)
        XCTAssertFalse(controller.isPeriodicHeartbeatRunning)
    }

    /// Ratchet: while recording an app-handoff dictation on the Type page (where no waveform is shown),
    /// high-frequency `.runtimeStatusChanged` level pushes do not trigger 12.5 Hz SQLite reads.
    func testTypePageThrottlesLevelOnlyRuntimeReadsDuringHandoffRecording() async throws {
        var clock = Date()
        let controller = KeyboardController(store: store, eventBus: bus)
        controller.now = { clock }
        controller.currentFullAccess = { true }
        controller.selectedSurface = .type
        controller.startObservingSharedState(hasOpenAccess: true)
        defer { controller.stopObservingSharedState() }

        let request = DictationRequest()
        try store.claimRequest(request)
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .recordingStarted))
        try store.saveKeyboardRuntimeStatus(.init(
            isActive: true, activeRequestID: request.id, phase: .recording,
            message: "Listening", supportsBackgroundStart: false, inputLevel: 0.25
        ))
        bus.post(.handoffStatusChanged)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.surface, .type)
        XCTAssertEqual(controller.inputLevel, 0.25, accuracy: 0.001)

        // Rapid level-only pushes inside 1.5 s are skipped (avoiding 12.5 Hz SQLite reads on the Type page).
        clock = clock.addingTimeInterval(0.2)
        try store.saveKeyboardRuntimeStatus(.init(
            isActive: true, activeRequestID: request.id, phase: .recording,
            message: "Listening", supportsBackgroundStart: false, inputLevel: 0.60
        ))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.inputLevel, 0.25, accuracy: 0.001, "level-only push inside 1.5 s must be skipped on Type page")

        clock = clock.addingTimeInterval(0.2)
        try store.saveKeyboardRuntimeStatus(.init(
            isActive: true, activeRequestID: request.id, phase: .recording,
            message: "Listening", supportsBackgroundStart: false, inputLevel: 0.90
        ))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.inputLevel, 0.25, accuracy: 0.001, "subsequent level-only push inside 1.5 s must stay throttled")

        // After 1.5 s, the next tick refreshes freshness (well within the 6 s connectionLost window).
        clock = clock.addingTimeInterval(1.5)
        bus.post(.runtimeStatusChanged)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.inputLevel, 0.90, accuracy: 0.001)
    }

    /// Ratchet: `KeyboardSessionKeeper` keeps background standby buffer size >= 4096, standby MainActor
    /// wakeups >= 4.0 s apart, and SIMD `vDSP_rmsqv` power calculation accurate and fast.
    func testKeyboardSessionKeeperStandbyRatchetsAndSimdPowerDB() throws {
        XCTAssertGreaterThanOrEqual(KeyboardSessionKeeper.bufferSize, 4_096)
        XCTAssertGreaterThanOrEqual(KeyboardSessionKeeper.standbyActivityInterval, 4.0)

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        buffer.frameLength = 4_096
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])

        // Silence -> -160 dB
        for i in 0..<4_096 { samples[i] = 0 }
        XCTAssertEqual(KeyboardSessionKeeper.powerDB(for: buffer), -160, accuracy: 0.001)

        // Constant 0.5 amplitude -> 20 * log10(0.5) ≈ -6.0206 dB
        for i in 0..<4_096 { samples[i] = 0.5 }
        XCTAssertEqual(KeyboardSessionKeeper.powerDB(for: buffer), -6.0206, accuracy: 0.01)

        // Throughput ceiling: 1,000 x 4,096 samples (~4.1M floats) via vDSP_rmsqv stays well under 50 ms.
        let clock = ContinuousClock()
        var lastDB: Float = -160
        let elapsed = clock.measure {
            for _ in 0..<1_000 {
                lastDB = KeyboardSessionKeeper.powerDB(for: buffer)
            }
        }
        XCTAssertEqual(lastDB, -6.0206, accuracy: 0.01)
        XCTAssertLessThan(elapsed, .milliseconds(50))
    }

    /// Ratchet: checking `InKeyboardDictationSession.availability` never triggers CoreML `prepareIfPossible()`.
    func testInKeyboardAvailabilityNeverEagerlyLoadsModel() {
        final class SpyModel: InKeyboardModelTranscribing {
            var canTranscribe = false
            var canPrepareOnDemand = true
            var isPreparing = false
            var displayName: String? = "Parakeet"
            var engineIdentifier: String? = "parakeet-keyboard"
            var prepareCalls = 0
            func prepareIfPossible() { prepareCalls += 1 }
            func transcribe(_ samples: [Float], requiresHeadroom: Bool) async throws -> InKeyboardModelTranscript {
                .init(text: "", engineIdentifier: "parakeet-keyboard")
            }
        }
        let spy = SpyModel()
        let session = InKeyboardDictationSession(model: spy)
        _ = session.availability(hasFullAccess: true)
        _ = session.availability(hasFullAccess: false)
        XCTAssertEqual(spy.prepareCalls, 0, "checking availability on keyboard open must never load CoreML models")
    }
}
