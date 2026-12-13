import XCTest
@testable import Muesli

/// First unit coverage for the keyboard extension.
///
/// `MuesliKeyboard/` was compiled into no test target, so every keyboard
/// regression was device-only. That gap is why a branch could pass its whole
/// suite and still ship a keyboard that would not start dictation.
///
/// These drive `KeyboardController` the way the extension does -- by writing
/// shared state and refreshing -- rather than by calling private helpers, so
/// they exercise the same cross-process path the real keyboard takes.
@MainActor
final class KeyboardControllerTests: XCTestCase {
    private var directory: URL!
    private var store: SharedStore!
    private var bus: StubEventBus!
    private var controller: KeyboardController!
    private var insertedText: [String] = []

    private let requestID = UUID()

    override func setUp() async throws {
        try await super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyboard-controller-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        bus = StubEventBus()
        store = LiveAppFixture.store(directory: directory, bus: bus)
        controller = KeyboardController(store: store, eventBus: bus)
        insertedText = []
        controller.textInserter = { [weak self] text in self?.insertedText.append(text) }
    }

    override func tearDown() async throws {
        controller = nil
        store = nil
        bus = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    func testCopyFallbackSettlesExistingKeyboardAfterReturningToHost() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        try store.saveResult(.init(requestID: requestID, text: "Saved speech", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(handoff(.copyRequired))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.dictationPhase, .finished)
        XCTAssertFalse(controller.showsActiveWaveform)
        XCTAssertTrue(insertedText.isEmpty)
        XCTAssertNoThrow(try store.claimRequest(.init()))
    }

    func testRecreatedKeyboardDeliversOlderResultWithoutDisturbingNewCapture() throws {
        let old = DictationRequest()
        try store.claimRequest(old)
        try store.saveKeyboardHandoffState(.init(requestID: old.id, phase: .recordingStarted))
        controller.prepareInitialPresentationState()
        try store.saveResult(.init(requestID: old.id, text: "Old speech", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(.init(requestID: old.id, phase: .resultReady))
        let next = DictationRequest(sourceBundleIdentifier: "muesli.action-button")
        try store.claimRequest(next)
        try store.saveKeyboardHandoffState(.init(requestID: next.id, phase: .recordingStarted))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.dictationPhase, .recording)
        XCTAssertEqual(insertedText, ["Old speech"])
        XCTAssertEqual(try store.keyboardHandoffState().requestID, next.id)
        XCTAssertEqual(try store.keyboardHandoffState().phase, .recordingStarted)
        let rebuilt = KeyboardController(store: store, eventBus: bus)
        rebuilt.textInserter = { [weak self] in self?.insertedText.append($0) }
        rebuilt.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["Old speech"])
        XCTAssertEqual(rebuilt.dictationPhase, .recording)
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
        XCTAssertEqual(try store.result(for: old.id)?.text, "Old speech")
    }

    func testPendingDeliveryWaitsForTextInserterAndManualInsertionAcknowledgesIt() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveResult(.init(requestID: requestID, text: "Waiting speech", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(handoff(.resultReady))
        controller.textInserter = nil
        controller.prepareInitialPresentationState()
        XCTAssertEqual(try store.pendingKeyboardDeliveries().count, 1)
        controller.textInserter = { [weak self] in self?.insertedText.append($0) }
        controller.insertLatestDictation()
        controller.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["Waiting speech"])
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
        XCTAssertEqual(controller.dictationPhase, .idle)
    }

    func testRecoveryRefreshPreservesStopAndCancelActions() throws {
        for action in [DictationCommandAction.stop, .cancel] {
            try store.clearKeyboardHandoffState()
            try store.saveKeyboardHandoffState(.init(
                requestID: requestID, phase: .recoveryRequested, recoveryAction: action
            ))
            controller.prepareInitialPresentationState()
            let url = try XCTUnwrap(controller.launchURL)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.queryItems?.first { $0.name == MuesliAppConstants.actionQueryItem }?.value,
                           action == .stop ? MuesliAppConstants.stopAction : MuesliAppConstants.cancelAction)
        }
    }

    func testPreparingKeyboardDoesNotClaimOrReplaceActionButtonRequest() throws {
        controller.prepareLaunchRequestIfNeeded()
        XCTAssertNil(try store.pendingRequest())
        let actionButton = DictationRequest(sourceBundleIdentifier: "muesli.action-button")
        try store.claimRequest(actionButton)
        controller.startDictation()
        XCTAssertEqual(try store.pendingRequest()?.id, actionButton.id)
        XCTAssertEqual(try store.keyboardHandoffState().requestID, actionButton.id)
        XCTAssertNil(try store.pendingCommand())
    }

    func testHeartbeatUsesCurrentAccessWithoutOverwritingStatus() throws {
        var access = false
        controller.currentFullAccess = { access }
        controller.statusText = "Listening"
        controller.publishVisibilityHeartbeat()
        XCTAssertEqual(try store.keyboardExtensionStatus()?.hasOpenAccess, false)
        access = true
        controller.publishVisibilityHeartbeat()
        XCTAssertEqual(try store.keyboardExtensionStatus()?.hasOpenAccess, true)
        XCTAssertEqual(controller.setupVerificationDetail, "Proves Keyboard and Full Access")
        XCTAssertEqual(controller.statusText, "Listening")
    }

    func testHeartbeatStorageFailurePreservesStatus() throws {
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        controller.currentFullAccess = { false }
        controller.statusText = "Keyboard verified • Enable Full Access"
        controller.publishVisibilityHeartbeat()
        XCTAssertEqual(controller.statusText, "Keyboard verified • Enable Full Access")
    }

    func testCancellationSurvivesLateTranscriptionAndKeyboardRecreation() throws {
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.5))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        controller.cancelActiveDictation()
        defer { controller.stopObservingSharedState() }
        try store.saveKeyboardHandoffState(handoff(.transcribingStarted))
        try store.saveResult(.init(requestID: requestID, text: "Do not insert cancelled speech", engineIdentifier: "test"))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.statusText, "Cancelling")
        XCTAssertFalse(controller.canCancelActiveDictation)
        XCTAssertTrue(insertedText.isEmpty)

        let rebuilt = KeyboardController(store: store, eventBus: bus)
        rebuilt.textInserter = { [weak self] in self?.insertedText.append($0) }
        rebuilt.prepareInitialPresentationState()
        XCTAssertEqual(rebuilt.statusText, "Cancelling")
        XCTAssertTrue(insertedText.isEmpty)
        try store.clearPendingCommand()
        try store.saveKeyboardHandoffState(handoff(.cancelled))
        rebuilt.prepareInitialPresentationState()
        XCTAssertFalse(rebuilt.showsActiveWaveform)
        XCTAssertTrue(insertedText.isEmpty)
    }

    func testAcknowledgedCancellationCannotResurrectAfterKeyboardRecreation() throws {
        try store.saveKeyboardHandoffState(handoff(.cancelled))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.5))
        try store.saveKeyboardHandoffState(handoff(.resultReady))
        try store.saveResult(.init(requestID: requestID, text: "Cancelled speech", engineIdentifier: "test"))
        let rebuilt = KeyboardController(store: store, eventBus: bus)
        rebuilt.textInserter = { [weak self] in self?.insertedText.append($0) }
        rebuilt.prepareInitialPresentationState()
        XCTAssertEqual(rebuilt.dictationPhase, .idle)
        XCTAssertFalse(rebuilt.canCancelActiveDictation)
        XCTAssertTrue(insertedText.isEmpty)
    }

    func testCompletedClipboardRequestIgnoresLateHandoffAndRuntime() throws {
        try store.saveKeyboardHandoffState(handoff(.copyRequired))
        try store.saveResult(.init(requestID: requestID, text: "Clipboard only", engineIdentifier: "test", source: ActionButtonCaptureSource.clipboard))
        controller.prepareInitialPresentationState()
        XCTAssertFalse(controller.showsActiveWaveform)
        XCTAssertTrue(insertedText.isEmpty)

        // The Shortcut may already have consumed the pickup while stale shared
        // handoff/runtime snapshots are still visible to the keyboard.
        try store.clearResult(for: requestID)
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.8))
        for phase: KeyboardHandoffPhase in [.resultReady, .transcribingStarted, .stopAcknowledged] {
            try store.saveKeyboardHandoffState(handoff(phase))
            controller.prepareInitialPresentationState()
            XCTAssertFalse(controller.showsActiveWaveform)
            XCTAssertFalse(controller.canCancelActiveDictation)
            XCTAssertTrue(insertedText.isEmpty)
        }
        let rebuilt = KeyboardController(store: store, eventBus: bus)
        rebuilt.textInserter = { [weak self] in self?.insertedText.append($0) }
        rebuilt.prepareInitialPresentationState()
        XCTAssertFalse(rebuilt.showsActiveWaveform)
        XCTAssertFalse(rebuilt.canCancelActiveDictation)
        XCTAssertTrue(insertedText.isEmpty)
        rebuilt.insertLatestDictation()
        XCTAssertEqual(insertedText, ["Clipboard only"])
    }

    // MARK: - Helpers

    private func recordingStatus(
        level: Double,
        request: UUID? = nil,
        age: TimeInterval = 0
    ) -> KeyboardRuntimeStatus {
        KeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: request ?? requestID,
            phase: .recording,
            supportsBackgroundStart: true,
            inputLevel: level,
            updatedAt: Date().addingTimeInterval(-age)
        )
    }

    private func handoff(_ phase: KeyboardHandoffPhase) -> KeyboardHandoffState {
        KeyboardHandoffState(requestID: requestID, phase: phase)
    }

    /// Replace the App Group directory with a file so every shared-store call throws.
    private func breakSharedStore() {
        try? FileManager.default.removeItem(at: directory)
        try? Data().write(to: directory)
    }

    // MARK: - Shared store errors

    func testStoreErrorWithFullAccessOnPointsToTheAppNotToFullAccess() {
        breakSharedStore()
        controller.currentFullAccess = { true }

        controller.insertLatestDictation()
        XCTAssertEqual(controller.statusText, KeyboardController.unreachableAppMessage)

        controller.startDictation()
        XCTAssertEqual(controller.statusText, KeyboardController.unreachableAppMessage)

        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.statusText, KeyboardController.unreachableAppMessage)
    }

    func testStoreErrorWithFullAccessOffStillAsksForFullAccess() {
        breakSharedStore()
        controller.currentFullAccess = { false }

        controller.insertLatestDictation()
        XCTAssertEqual(controller.statusText, "Enable Full Access")

        controller.startDictation()
        XCTAssertEqual(controller.statusText, "Enable Full Access")

        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.statusText, "Waiting for Full Access")
    }

    // MARK: - Waveform

    /// iOS destroys and rebuilds the keyboard constantly -- three times inside
    /// one thirty-second dictation, per device diagnostics. A rebuilt keyboard
    /// has adopted no request yet, and previously that made it discard levels
    /// that were fractions of a second old, collapsing every bar to zero while
    /// the pill still said "Listening".
    func testARebuiltKeyboardStillRendersTheWaveform() throws {
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.62))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))

        controller.prepareInitialPresentationState()

        XCTAssertEqual(controller.dictationPhase, .recording)
        XCTAssertEqual(controller.inputLevel, 0.62, accuracy: 0.001)
        XCTAssertTrue(controller.showsActiveWaveform)
    }

    /// The freshness rule still has to hold: a recording whose levels stopped
    /// arriving is stalled, and the bars should settle rather than freeze on
    /// whatever arrived last.
    func testAStalledRecordingSettlesTheWaveform() throws {
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.62, age: 5))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))

        controller.prepareInitialPresentationState()

        XCTAssertEqual(controller.inputLevel, 0)
    }

    /// The waveform follows whatever the app is recording, without checking
    /// that the level names the request this keyboard adopted.
    ///
    /// That match used to be required. It was not protecting anything: a
    /// recording the keyboard does not own blocks the keyboard and hides the
    /// waveform card entirely, so there is no path where a foreign level is
    /// drawn. What it did do was blank the waveform every time iOS rebuilt the
    /// keyboard, because a rebuilt one has adopted no request yet.
    func testTheWaveformFollowsWhateverTheAppIsRecording() throws {
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.62))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.inputLevel, 0.62, accuracy: 0.001)

        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.9, request: UUID()))
        controller.prepareInitialPresentationState()

        XCTAssertEqual(controller.inputLevel, 0.9, accuracy: 0.001)
    }

    /// The controller outlives a dismissal, so a retained level was replayed
    /// through the launch snapshot on the way back in.
    func testDismissalSettlesLiveInput() throws {
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.62))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.inputLevel, 0.62, accuracy: 0.001)

        controller.stopObservingSharedState()

        XCTAssertEqual(controller.inputLevel, 0)
        XCTAssertEqual(controller.liveTranscript, "")
    }

    // MARK: - Model selection

    func testReadyModelCanBeSelectedThroughSharedRequestChannel() throws {
        let parakeet = KeyboardTranscriptionModelOption(
            rawValue: "parakeet-tdt-ctc-110m",
            displayName: "Parakeet 110M",
            shortName: "Parakeet 110M",
            capabilityLabel: "English only",
            isReady: true
        )
        let whisper = KeyboardTranscriptionModelOption(
            rawValue: "whisper-tiny-en",
            displayName: "Whisper Tiny English",
            shortName: "Whisper Tiny",
            capabilityLabel: "English only",
            isReady: true
        )
        try store.saveKeyboardModelCatalog(.init(
            selectedRawValue: parakeet.rawValue,
            models: [parakeet, whisper],
            canSelectModels: true
        ))

        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.modelChipTitle, "Parakeet 110M")
        XCTAssertEqual(controller.readyTranscriptionModels, [parakeet, whisper])

        controller.selectTranscriptionModel(whisper)

        XCTAssertEqual(
            try store.keyboardModelSelectionRequest()?.modelRawValue,
            whisper.rawValue,
            "the app still adopts the pick when it next runs"
        )
        XCTAssertFalse(controller.isModelSelectionPending, "the keyboard switches without waiting for the app")
        XCTAssertEqual(controller.modelChipTitle, "Whisper Tiny")
        XCTAssertEqual(try store.keyboardModelCatalog()?.selectedRawValue, whisper.rawValue)
        XCTAssertTrue(bus.postedEvents.contains(.modelSelectionRequested))
    }

    func testModelMenuOffersOnlyModelsTheKeyboardCanRun() throws {
        func option(_ id: String, _ name: String) -> KeyboardTranscriptionModelOption {
            .init(rawValue: id, displayName: name, shortName: name, capabilityLabel: "", isReady: true)
        }
        let redux = option("parakeet-redux", "Redux")
        let whisper = option("whisper-large-turbo", "Whisper Large")
        let apple = option("apple-speech", "Apple Speech")
        try store.saveKeyboardModelCatalog(.init(
            selectedRawValue: whisper.rawValue,
            models: [redux, whisper, apple],
            canSelectModels: true
        ))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.readyTranscriptionModels, [redux, whisper, apple], "the handoff can run any model")

        controller.keyboardRunnableModelIDs = { ["parakeet-redux"] }

        XCTAssertEqual(controller.readyTranscriptionModels, [redux, apple], "a model that can't run in the keyboard is hidden")
        XCTAssertEqual(controller.modelChipTitle, "Apple Speech", "the chip names the engine actually used")
    }

    func testModelSelectionIsDisabledDuringActiveDictation() throws {
        let parakeet = KeyboardTranscriptionModelOption(
            rawValue: "parakeet-tdt-ctc-110m",
            displayName: "Parakeet 110M",
            shortName: "Parakeet 110M",
            capabilityLabel: "English only",
            isReady: true
        )
        let whisper = KeyboardTranscriptionModelOption(
            rawValue: "whisper-tiny-en",
            displayName: "Whisper Tiny English",
            shortName: "Whisper Tiny",
            capabilityLabel: "English only",
            isReady: true
        )
        try store.saveKeyboardModelCatalog(.init(
            selectedRawValue: parakeet.rawValue,
            models: [parakeet, whisper],
            canSelectModels: true
        ))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.6))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))

        controller.prepareInitialPresentationState()
        controller.selectTranscriptionModel(whisper)

        XCTAssertFalse(controller.canSelectTranscriptionModel)
        XCTAssertNil(try store.keyboardModelSelectionRequest())
    }

    // MARK: - Terminal states

    func testAnInsertedSessionLeavesNoActiveCard() throws {
        try store.saveKeyboardHandoffState(handoff(.inserted))

        controller.prepareInitialPresentationState()

        XCTAssertEqual(controller.dictationPhase, .idle)
        XCTAssertFalse(controller.showsActiveWaveform)
        XCTAssertFalse(controller.canCancelActiveDictation)
    }

    func testACancelledSessionLeavesNoActiveCard() throws {
        try store.saveKeyboardHandoffState(handoff(.cancelled))

        controller.prepareInitialPresentationState()

        XCTAssertEqual(controller.dictationPhase, .idle)
        XCTAssertFalse(controller.showsActiveWaveform)
    }

    // MARK: - Two-pass preview

    private func streamPartials(_ partials: [String]) throws {
        for partial in partials {
            try store.saveKeyboardLiveTranscript(.init(requestID: requestID, text: partial, isFinal: false))
            controller.prepareInitialPresentationState()
        }
    }

    func testLivePartialsAreNeverInsertedAndOnlyTheFinalTextIsInsertedOnce() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.4))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        try streamPartials(["hello", "hello world", "hello world how are"])
        XCTAssertEqual(controller.livePreview, .init(text: "hello world how are", phase: .listening))
        XCTAssertNotNil(controller.recordingStartedAt)
        XCTAssertTrue(insertedText.isEmpty, "a partial reached the host field")

        try store.saveKeyboardHandoffState(handoff(.transcribingStarted))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.livePreview, .init(text: "hello world how are", phase: .finalizing))
        XCTAssertTrue(insertedText.isEmpty)

        // What deliverKeyboardTranscript writes: the final text as isFinal, then resultReady.
        try store.saveKeyboardLiveTranscript(.init(requestID: requestID, text: "Hello world, how are you?", isFinal: true))
        controller.prepareInitialPresentationState()
        XCTAssertNotEqual(controller.livePreview?.text, "Hello world, how are you?", "the final text flashed as a preview")
        try store.saveResult(.init(requestID: requestID, text: "Hello world, how are you?", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(handoff(.resultReady))
        controller.prepareInitialPresentationState()
        controller.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["Hello world, how are you?"])
        XCTAssertNil(controller.livePreview)
    }

    func testCancellingClearsThePreviewAndInsertsNothing() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.4))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        try streamPartials(["do not keep this"])
        XCTAssertNotNil(controller.livePreview)
        controller.cancelActiveDictation()
        defer { controller.stopObservingSharedState() }
        try store.clearPendingCommand()
        try store.saveKeyboardHandoffState(handoff(.cancelled))
        controller.prepareInitialPresentationState()
        XCTAssertNil(controller.livePreview)
        XCTAssertTrue(insertedText.isEmpty)
    }

    func testIOSDictationStartingEndsTheRecordingAndInsertsNothing() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.4))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        try streamPartials(["do not keep this"])
        defer { controller.stopObservingSharedState() }
        controller.systemDictationDidStart()
        XCTAssertEqual(try store.pendingCommand()?.action, .cancel)
        XCTAssertTrue(insertedText.isEmpty)
    }

    func testIOSDictationStartingWhileIdleChangesNothing() throws {
        controller.prepareInitialPresentationState()
        controller.systemDictationDidStart()
        XCTAssertNil(try store.pendingCommand())
    }

    func testTheKeyboardReportsWhetherIOSDictationIsOn() throws {
        controller.systemDictationEnabled = true
        controller.publishVisibilityHeartbeat()
        XCTAssertEqual(try store.keyboardExtensionStatus()?.systemDictationEnabled, true)
        controller.stopObservingSharedState()
        XCTAssertEqual(try store.keyboardExtensionStatus()?.systemDictationEnabled, true)
    }

    // Keyboard hidden at completion: the app copies instead (copyRequired). The preview clears, nothing is inserted.
    func testClipboardFallbackClearsThePreviewWithoutInserting() throws {
        try store.claimRequest(.init(id: requestID))
        try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.4))
        try store.saveKeyboardHandoffState(handoff(.recordingStarted))
        controller.prepareInitialPresentationState()
        try streamPartials(["copied instead"])
        try store.saveResult(.init(requestID: requestID, text: "Copied instead.", engineIdentifier: "test"))
        try store.saveKeyboardHandoffState(handoff(.copyRequired))
        controller.prepareInitialPresentationState()
        XCTAssertNil(controller.livePreview)
        XCTAssertTrue(insertedText.isEmpty)
    }

    // Full Access off: the App Group is unreachable, so there is no preview and nothing to insert.
    func testWithoutSharedStoreAccessThereIsNoPreview() throws {
        breakSharedStore()
        controller.currentFullAccess = { false }
        controller.prepareInitialPresentationState()
        XCTAssertNil(controller.livePreview)
        XCTAssertTrue(insertedText.isEmpty)
    }

    // MARK: - Insertion

    func testCopyRequiredResultDoesNotInsertIntoANewKeyboardField() throws {
        let result = DictationResult(requestID: requestID, text: "Saved from Action Button", engineIdentifier: "test", source: "action_button")
        try store.saveResult(result)
        try store.saveKeyboardHandoffState(handoff(.copyRequired))

        controller.prepareInitialPresentationState()
        controller.prepareInitialPresentationState()

        XCTAssertTrue(insertedText.isEmpty)
        XCTAssertFalse(controller.showsActiveWaveform)
        XCTAssertFalse(controller.canCancelActiveDictation)
        XCTAssertEqual(try store.result(for: requestID)?.text, result.text)
    }

    func testActionButtonResultInsertsOnceThroughActiveKeyboard() throws {
        let result = DictationResult(requestID: requestID, text: "From the button", engineIdentifier: "test", source: "action_button")
        try store.saveResult(result)
        try store.saveKeyboardHandoffState(handoff(.resultReady))

        controller.prepareInitialPresentationState()
        controller.prepareInitialPresentationState()

        XCTAssertEqual(insertedText, [result.text])
        XCTAssertEqual(try store.result(for: requestID)?.text, result.text)
        XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
    }

    func testVisibleKeyboardTracksActionButtonAudioWithoutInsertingItsResult() throws {
        for source in [ActionButtonCaptureSource.standard, ActionButtonCaptureSource.clipboard] {
            let request = UUID()
            try store.claimRequest(.init(id: request))
            try store.saveKeyboardRuntimeStatus(recordingStatus(level: 0.7, request: request))
            try store.saveKeyboardHandoffState(.init(requestID: request, phase: .recordingStarted))
            controller.prepareInitialPresentationState()
            XCTAssertEqual(controller.dictationPhase, .recording)
            XCTAssertEqual(controller.inputLevel, 0.7, accuracy: 0.001)
            try store.saveResult(.init(requestID: request, text: "Clipboard speech", engineIdentifier: "test", source: source))
            try store.saveKeyboardHandoffState(.init(requestID: request, phase: .copyRequired))
            controller.prepareInitialPresentationState()
            XCTAssertFalse(controller.showsActiveWaveform)
            XCTAssertTrue(insertedText.isEmpty)
            XCTAssertTrue(try store.pendingKeyboardDeliveries().isEmpty)
        }
    }

    func testACompletedResultIsInsertedOnce() throws {
        let result = DictationResult(requestID: requestID, text: "hello there", engineIdentifier: "test")
        try store.saveResult(result)
        try store.saveKeyboardHandoffState(handoff(.resultReady))

        controller.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["hello there"])

        // A second refresh must not paste the same transcript again.
        controller.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["hello there"])
    }

    func testInsertedHandoffSurvivesKeyboardRecreationAndLateStatus() throws {
        let result = DictationResult(requestID: requestID, text: "already sent", engineIdentifier: "test")
        try store.saveResult(result)
        try store.saveKeyboardHandoffState(handoff(.resultReady))
        controller.prepareInitialPresentationState()
        controller = KeyboardController(store: store, eventBus: bus)
        controller.textInserter = { [weak self] text in self?.insertedText.append(text) }
        for phase: KeyboardHandoffPhase in [.transcribingStarted, .resultReady, .recordingStarted] {
            try store.saveKeyboardHandoffState(handoff(phase))
            controller.prepareInitialPresentationState()
            XCTAssertEqual(try store.keyboardHandoffState().phase, .inserted)
            XCTAssertEqual(controller.dictationPhase, .idle)
            XCTAssertFalse(controller.isPrimaryButtonDisabled)
        }
        XCTAssertEqual(insertedText, ["already sent"])
        let next = UUID()
        try store.claimRequest(.init(id: next))
        try store.saveKeyboardHandoffState(.init(requestID: next, phase: .recordingStarted))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(controller.dictationPhase, .recording, "A completed request must not block the next one")
    }

    func testLateResultReadyCannotReopenInsertedRequest() throws {
        let result = DictationResult(requestID: requestID, text: "already sent", engineIdentifier: "test")
        try store.saveResult(result)
        try store.saveKeyboardHandoffState(handoff(.resultReady))
        controller.prepareInitialPresentationState()
        XCTAssertEqual(insertedText, ["already sent"])
        XCTAssertEqual(controller.dictationPhase, .idle)

        // The app, still inside an await gap, writes .resultReady for a request
        // the keyboard has already inserted and marked .inserted.
        try store.saveKeyboardHandoffState(handoff(.resultReady))

        do {
            controller.prepareInitialPresentationState()
            XCTAssertEqual(
                controller.dictationPhase,
                .idle,
                "text was already inserted, so the keyboard must not return to a working state"
            )
            XCTAssertFalse(controller.isPrimaryButtonDisabled, "the user cannot start another dictation")
        }
    }

    // MARK: - In-keyboard dictation live typing

    private func makeInKeyboardController(
        clock: ManualLiveTypingScheduler,
        host: FakeProxyHost,
        engine: FakeInKeyboardEngine
    ) -> KeyboardController {
        let controller = KeyboardController(store: store, eventBus: bus, liveTypingScheduler: clock.scheduler)
        controller.inKeyboardDictation = engine
        controller.currentFullAccess = { true }
        host.attach(to: controller)
        controller.prepareInitialPresentationState()
        return controller
    }

    private func settle(_ clock: ManualLiveTypingScheduler, _ host: FakeProxyHost) {
        for _ in 0..<4 {
            clock.advance(0.25)
            host.pump()
        }
    }

    /// In-keyboard dictation used to show partials in the strip and dump everything at the end. Now the partials
    /// are marked into the field as they arrive, so the user watches their words appear where they will stay.
    func testInKeyboardPartialsTypeLiveIntoTheHostField() throws {
        let clock = ManualLiveTypingScheduler()
        let host = FakeProxyHost()
        let engine = FakeInKeyboardEngine()
        controller = makeInKeyboardController(clock: clock, host: host, engine: engine)

        controller.startDictation()
        XCTAssertTrue(controller.isInKeyboardCaptureActive)
        engine.handlers?.onListening()
        engine.handlers?.onPartial("Hello there")
        settle(clock, host)

        XCTAssertEqual(host.document, "Hello there")
        XCTAssertGreaterThan(host.markedLength, 0, "marked words can still be revised by the final pass")
        XCTAssertEqual(controller.liveTranscript, "Hello there")
        XCTAssertNil(controller.livePreview, "the field is the preview while live typing writes to it")
    }

    /// Stop hands the final Parakeet transcript to live typing, which replaces the marked words in place instead of
    /// inserting a second copy after them.
    func testStopReplacesLiveWordsWithTheFinalTranscriptInPlace() throws {
        let clock = ManualLiveTypingScheduler()
        let host = FakeProxyHost()
        let engine = FakeInKeyboardEngine()
        controller = makeInKeyboardController(clock: clock, host: host, engine: engine)

        controller.startDictation()
        engine.handlers?.onPartial("hello world how are")
        settle(clock, host)
        XCTAssertEqual(host.document, "hello world how are")

        controller.primaryAction()
        XCTAssertEqual(engine.finishCount, 1, "Stop ends the recording")
        XCTAssertEqual(controller.dictationPhase, .transcribing)

        engine.handlers?.onCompleted("Hello world, how are you?", InKeyboardDictationSession.engineIdentifier)
        settle(clock, host)

        XCTAssertEqual(host.document, "Hello world, how are you?")
        XCTAssertEqual(host.markedLength, 0)
        XCTAssertEqual(controller.dictationPhase, .idle)
        XCTAssertEqual(controller.statusText, "Inserted")
        XCTAssertEqual(try store.resultsHistory().first?.text, "Hello world, how are you?")
    }

    /// Cancel takes the marked words back out, so nothing half-heard is left in the field.
    func testCancelRemovesLiveWordsFromTheField() throws {
        let clock = ManualLiveTypingScheduler()
        let host = FakeProxyHost()
        let engine = FakeInKeyboardEngine()
        controller = makeInKeyboardController(clock: clock, host: host, engine: engine)

        controller.startDictation()
        engine.handlers?.onPartial("Never mind")
        settle(clock, host)
        XCTAssertEqual(host.document, "Never mind")

        controller.cancelActiveDictation()
        settle(clock, host)

        XCTAssertEqual(host.document, "")
        XCTAssertEqual(engine.cancelCount, 1)
        XCTAssertEqual(controller.dictationPhase, .idle)
        XCTAssertTrue(try store.resultsHistory().isEmpty)
    }

    /// A host that ignores marked text shows nothing, so the strip keeps the preview and the final text is inserted
    /// at the cursor the way it always was.
    func testAHostThatRejectsMarkedTextFallsBackToTheStripAndPlainInsert() throws {
        let clock = ManualLiveTypingScheduler()
        let host = FakeProxyHost(behavior: .ignoresMarked)
        let engine = FakeInKeyboardEngine()
        controller = makeInKeyboardController(clock: clock, host: host, engine: engine)

        controller.startDictation()
        engine.handlers?.onPartial("Hello there")
        settle(clock, host)

        XCTAssertEqual(host.document, "")
        XCTAssertNotNil(controller.livePreview, "the strip previews while the host cannot take marked words")

        controller.primaryAction()
        engine.handlers?.onCompleted("Hello there.", InKeyboardDictationSession.engineIdentifier)
        settle(clock, host)

        XCTAssertEqual(host.document, "Hello there.")
        XCTAssertEqual(host.markedLength, 0)
        XCTAssertEqual(controller.dictationPhase, .idle)
    }
}

@MainActor
private final class FakeInKeyboardEngine: InKeyboardDictating {
    var availability: InKeyboardDictationAvailability = .available
    private(set) var handlers: InKeyboardDictationHandlers?
    private(set) var startCount = 0
    private(set) var finishCount = 0
    private(set) var cancelCount = 0

    func availability(hasFullAccess: Bool) -> InKeyboardDictationAvailability {
        hasFullAccess ? availability : .needsFullAccess
    }

    func start(handlers: InKeyboardDictationHandlers) -> Bool {
        startCount += 1
        self.handlers = handlers
        return true
    }

    func finish() { finishCount += 1 }

    func cancel() {
        cancelCount += 1
        handlers = nil
    }

    var holdsModelAudio: Bool { false }
}

final class StubEventBus: CrossProcessEventStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CrossProcessEvent] = []

    var postedEvents: [CrossProcessEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func post(_ event: CrossProcessEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    /// Never yields: these tests drive refreshes explicitly so assertions are
    /// deterministic rather than racing a notification.
    func events() -> AsyncStream<CrossProcessEvent> {
        AsyncStream { _ in }
    }
}
