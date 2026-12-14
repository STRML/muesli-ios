import AVFoundation
import Foundation
@preconcurrency import FluidAudio
import Observation
import UIKit
import UserNotifications

struct NotepadBurstCompletion: Equatable, Identifiable {
    let id: UUID
    let sessionID: UUID
    let text: String
}

private struct PendingNotepadTranscription: Sendable {
    let id: UUID
    let sessionID: UUID
    let model: LocalTranscriptionModel
    let audioURL: URL
}


private enum ActionButtonCaptureFailure: LocalizedError {
    case liveActivityUnavailable

    var errorDescription: String? {
        "Turn on Live Activities for Muesli, then try the Action Button again."
    }
}

private enum RecordingStartOutcome: Sendable, Equatable {
    case started
    case failed(String)
}

@MainActor
@Observable
final class DictationCoordinator {
    private var recordingStartupInProgress = false
    /// Who last cancelled a dictation, so the task that finds its request gone can say why.
    private var lastDictationCancel: (request: UUID, source: DictationCancelSource)?
    private static let onboardingCompletedKey = "muesli.onboarding.completed"
    private static let userNameKey = "muesli.onboarding.userName"
    private static let useCaseKey = "muesli.onboarding.useCase"
    private static let offlineTranscriptionNoProgressTimeout: TimeInterval = 90

    private let store: SharedStore
    private let eventBus: any CrossProcessEventStreaming
    /// This process launch. Every request the app works on is stamped with it, and the heartbeat proves it is alive.
    @ObservationIgnored private let boot: AppBootIdentity
    @ObservationIgnored private let readinessPublisher: AppReadinessPublisher
    /// When the current model load began, and why the last one failed, for the readiness record.
    @ObservationIgnored private var modelLoadStartedAt: Date?
    @ObservationIgnored private var modelFailure: ReadinessModelFailure?
    /// The readiness trip the keyboard sent the user on, while it lasts. Drives the Preparing screen.
    private(set) var prepareTrip: PrepareTrip?
    @ObservationIgnored private var notificationsAllowedForPrepare = false
    private let voiceNoteCheckpointStore: VoiceNoteCheckpointStore
    private let engine = FluidAudioTranscriptionEngine()
    private let recorder = AudioRecorder()
    private var meetingRecorder: StreamingMeetingRecorder?
    private var realtimeDictationRecorder: StreamingMeetingRecorder?
    private var realtimeDictationBufferPipe: RealtimeAudioBufferPipe?
    /// Resolves to whether the streaming session started; a preview that cannot load never fails the dictation.
    private var realtimeDictationProcessingTask: Task<Bool, Never>?
    /// The engine streaming the current dictation: the selected model when it streams, else the preview engine.
    private var realtimeDictationEngine: FluidAudioTranscriptionEngine?
    private var realtimeDictationStreamIsFromFinalModel = true
    /// Stamps each stream so callbacks and the start path of an abandoned one can tell they are stale.
    private var realtimeStreamGeneration = StreamGeneration()
    /// True once the current stream's engine session is open; false while its model is still loading.
    private var isRealtimeDictationSessionReady = false
    /// The latest stream task, so the next one starts only after the previous one has finished with the engine.
    private var lastRealtimeDictationTask: Task<Bool, Never>?
    /// Parakeet Realtime EOU beside a non-streaming selected model, so keyboard dictation shows live words.
    private let livePreviewEngine = FluidAudioTranscriptionEngine()
    /// On-device Apple Speech fallback when neither the selected model nor Parakeet EOU can stream.
    private var appleSpeechLivePreview: AppleSpeechLivePreviewSession?
    private var livePreviewResidency = LivePreviewResidency()
    private(set) var isLivePreviewModelDownloading = false
    private(set) var livePreviewDownloadProgress: Double?
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    private var realtimeDictationChunksDirectory: URL?
    private var isRealtimeDictationSessionActive = false
    private var realtimeDictationCommittedText = ""
    private var meetingVadController: StreamingVadController?
    private let keyboardSessionKeeper = KeyboardSessionKeeper()
    private let liveActivityController = MuesliLiveActivityController()
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored private var waveformPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var waveformPreviewSessionID: UUID?
    var waveformPreviewFailure: String?
    var waveformPreviewIsProcessing = false
    var finishWaveformPreview: (() -> Void)?
    var waveformPreviewCopyPublished = false
    @ObservationIgnored private var waveformPreviewBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var waveformPreviewStopRequested = false
    #endif
    #if DEBUG
    var finishMeetingSummaryPreview: (() -> Void)?
    #endif
    @ObservationIgnored private var startupLiveActivityCleanupTask: Task<Void, Never>?
    private var modelPreparationTask: Task<Void, Never>?
    private var modelPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private let modelPrewarmHistory = ModelPrewarmHistoryStore()
    private var meteringTask: Task<Void, Never>?
    @ObservationIgnored private var liveActivityMeterTask: Task<Void, Never>?
    @ObservationIgnored private var liveActivityMeterGeneration = UUID()
    @ObservationIgnored private var liveActivityWaveformSampler = MuesliLiveActivityWaveformSampler()
    private var recordingTimerTask: Task<Void, Never>?
    @ObservationIgnored private var recordingTimerStartedAt: Date?
    @ObservationIgnored nonisolated(unsafe) private var sharedEventObservationTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var longVoiceNoteRecoveryTask: Task<Void, Never>?
    private var keyboardCommandProcessingInProgress = false
    private var keyboardSessionRetryTask: Task<Void, Never>?
    private var keyboardSessionRetryAttempt = 0
    private var keyboardWaveformLevelThrottle = MuesliWaveformLevelThrottle()
    private var keyboardRuntimeStatusPublishPolicy = KeyboardRuntimeStatusPublishPolicy()
    @ObservationIgnored private let voiceRewriteService = VoiceRewriteService { system, user in
        try await MeetingSummaryClient.completeForQuill(system: system, user: user)
    }
    private let keyboardRuntimeStatusQueue = DispatchQueue(
        label: "com.samuelreed.muesli.keyboard-runtime-status",
        qos: .utility
    )
    private var persistentKeyboardSessionRequestIDs = Set<UUID>()
    @ObservationIgnored private var pipelinedNotepadSessionIDs = Set<UUID>()
    @ObservationIgnored private var notepadTranscriptionTasks = [UUID: Task<Void, Never>]()
    @ObservationIgnored private var pendingNotepadTranscriptions = [UUID: PendingNotepadTranscription]()
    @ObservationIgnored private var notepadTranscriptionTail: Task<Void, Never>?
    @ObservationIgnored private var notepadTranscriptionTailID: UUID?
    @ObservationIgnored private var cancelledNotepadTranscriptionSessionIDs = Set<UUID>()
    var notepadBurstCompletions: [NotepadBurstCompletion] = []
    private var iCloudSyncTask: Task<Void, Never>?
    private var iCloudRemoteRefreshTask: Task<Void, Never>?
    private var pendingICloudSyncIntent: MuesliCKSyncIntent = []
    private var pendingICloudSyncReason: String?
    private var iCloudSyncGeneration = 0
    @ObservationIgnored private var historyPresentationPublicationIsSuspended = false
    @ObservationIgnored private var historyRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var historyRefreshRequests = 0
    @ObservationIgnored private var historySnapshotGeneration: UInt64 = 0
    /// Replaceable in tests, like `syncKeyboardModels`.
    @ObservationIgnored var historySnapshotLoader: @Sendable () throws -> SharedStoreHistorySnapshot
    @ObservationIgnored private var lastPublishedKeyboardModelCatalog: KeyboardTranscriptionModelCatalog?
    @ObservationIgnored private let iCloudSyncRuntime = MuesliCKSyncRuntime.shared
    @ObservationIgnored nonisolated(unsafe) private var iCloudRemoteChangesObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var iCloudSyncProgressObserver: NSObjectProtocol?
    private var onboardingModelReadyCueModel: LocalTranscriptionModel?
    private var meetingChunkTasks: [Task<MeetingChunkTranscription?, Never>] = []
    private var meetingChunkTranscriptions: [MeetingChunkTranscription] = []
    private var meetingChunksDirectory: URL?
    private var meetingLifecycleState = MeetingLifecycleState()
    private var meetingLifecycleRunner: MeetingLifecycleRunner?
    private var voiceNoteLifecycleState = VoiceNoteLifecycleState()
    private var voiceNoteLifecycleRunner: VoiceNoteLifecycleRunner?
    private let meetingVadQueue = DispatchQueue(label: "com.samuelreed.muesli.meeting-vad")
    private var transcriptionBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    nonisolated(unsafe) private var audioRouteObserver: NSObjectProtocol?
    nonisolated(unsafe) private var audioInterruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaServicesResetObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenLockObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenUnlockObserver: NSObjectProtocol?
    private var keyboardIdleShutoffTask: Task<Void, Never>?
    /// Set when the screen locks mid-dictation, so the mic goes off as soon as that request is over.
    private var keyboardMicOffWhenIdle = false

    private var activeRequest: DictationRequest?
    private var activeSession: RecordingSession?
    private var keyboardSessionState = KeyboardSessionState()
    private var keyboardMicSession: KeyboardMicSession { keyboardSessionState.micSession }
    private let keyboardMicActivity = KeyboardMicActivityController()
    var isKeyboardMicOn: Bool { keyboardMicSession.id != nil && isKeyboardSessionArmed && keyboardSessionKeeper.isRunning }

    var isKeyboardHandoffActive: Bool { keyboardSessionState.isKeyboardHandoffActive }
    var isKeyboardSessionArmed: Bool { keyboardSessionState.isArmed }
    var isModelPrewarmInProgress: Bool { modelPrewarmTask != nil }
    var shouldShowLaunchWarmup: Bool {
        #if DEBUG
        guard !Self.shouldSkipModelPrewarmForTesting() else { return false }
        #endif
        guard hasCompletedOnboarding, !isSelectedModelDownloadSuppressed else { return false }
        // The splash only waits for work that is happening or about to. When opening the app no longer warms the
        // model, there is nothing to wait for.
        if isModelPrewarmInProgress || modelPreparation.isPreparing { return true }
        switch prewarmDecision(for: .launchScreen, loadInFlight: false) {
        case .load, .download: return true
        case .skip: return false
        }
    }

    private func prewarmDecision(
        for trigger: ModelPrewarmPolicy.Trigger,
        loadInFlight: Bool
    ) -> ModelPrewarmPolicy.Decision {
        let model = selectedTranscriptionModel
        return ModelPrewarmPolicy.decide(
            trigger: trigger,
            isDownloaded: model.isDownloaded,
            isLoaded: modelPreparation.isReady,
            loadInFlight: loadInFlight,
            history: modelPrewarmHistory.history(for: model.rawValue),
            stamp: boot.stamp.loadKey,
            now: Date()
        )
    }
    private var isKeyboardHotMicEngineReady: Bool {
        isKeyboardSessionArmed && keyboardSessionKeeper.canAcceptStartCommand
    }
    private var canStartKeyboardRequestsInBackground: Bool {
        isKeyboardHotMicEngineReady
            && !isRecording
            && !hasMeetingRecordingInProgress
            && activeRequest == nil
            && statusText != "Transcribing"
            && !isRemovingTranscriptionModel
    }
    var keyboardSessionStatusText: String { keyboardSessionState.statusText }
    var iCloudSyncStatusText: String?
    var isICloudSyncInProgress = false
    var settingsNavigationRequestID: UUID?
    /// Meeting to open after a tap on its Live Activity.
    var meetingNavigationRequestID: UUID?
    var inputSettingsNavigationRequestID: UUID?
    var syncSetupRequestID: UUID? {
        didSet {
            if syncSetupRequestID == nil {
                syncSetupSource = nil
            }
        }
    }

    private static let keyboardSessionRetryMessage = "Retrying session standby"
    private static let keyboardSessionUnavailableMessage = "Session standby unavailable. Tap Start to record normally."
    private static let keyboardSessionMaxRetryAttempts = 3
    private static let keyboardSessionRetryBaseDelaySeconds: TimeInterval = 15
    var syncSetupSource: String?
    var hasCompletedOnboarding = UserDefaults.standard.bool(forKey: onboardingCompletedKey)
    var userName = UserDefaults.standard.string(forKey: userNameKey) ?? ""
    var selectedUseCase = OnboardingUseCase(
        rawValue: UserDefaults.standard.string(forKey: useCaseKey) ?? ""
    ) ?? .keyboardDictation
    var selectedTranscriptionModel = MuesliPreferences.transcriptionModel {
        didSet {
            guard oldValue != selectedTranscriptionModel else { return }
            UserDefaults.standard.removeObject(
                forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey
            )
            UserDefaults.standard.set(
                selectedTranscriptionModel.rawValue,
                forKey: MuesliPreferences.transcriptionModelKey
            )
            requestKeyboardModelSync()
            let preparationTask = modelPreparationTask
            modelPreparationTask = nil
            preparationTask?.cancel()
            modelPrewarmTask?.cancel()
            modelPrewarmTask = nil
            if oldValue != .parakeetRealtimeEou120m || !isLivePreviewModelDownloading {
                let previousModel = oldValue
                Task { await ModelBackgroundDownloadService.shared.cancelDownload(for: previousModel) }
            }
            modelPrewarmHistory.reset(modelID: oldValue.rawValue)
            modelPrewarmHistory.reset(modelID: selectedTranscriptionModel.rawValue)
            modelPreparation = ModelPreparationState(
                status: "\(selectedTranscriptionModel.shortName) is not downloaded",
                detail: selectedTranscriptionModel.detail
            )
            AppTelemetry.signal(
                "transcription_model_selected",
                parameters: ["engine": selectedTranscriptionModel.engineIdentifier]
            )
            publishKeyboardModelCatalog()
            automaticallyPrepareSelectedModelIfNeeded()
            if selectedTranscriptionModel.supportsRealtimeStreaming {
                // One engine now streams and transcribes; the dedicated preview copy is redundant.
                releaseDedicatedLivePreviewEngine()
            }
        }
    }
    var modelPreparation = ModelPreparationState() {
        didSet { modelPreparationDidChange(from: oldValue) }
    }
    private(set) var downloadedTranscriptionModels = Set(LocalTranscriptionModel.allCases.filter { $0.isDownloaded })

    #if DEBUG
    private var uiTestDownloadedModels: Set<LocalTranscriptionModel>?
    #endif

    func refreshDownloadedModels(isDownloaded: ((LocalTranscriptionModel) -> Bool)? = nil) {
        let exists: (LocalTranscriptionModel) -> Bool
        if let isDownloaded {
            exists = isDownloaded
        } else {
            #if DEBUG
            if let fixture = uiTestDownloadedModels {
                exists = { fixture.contains($0) }
            } else {
                exists = { $0.isDownloaded }
            }
            #else
            exists = { $0.isDownloaded }
            #endif
        }
        let downloaded = Set(LocalTranscriptionModel.allCases.filter(exists))
        if downloaded != downloadedTranscriptionModels {
            // A download or removal changes which models the keyboard can run.
            downloadedTranscriptionModels = downloaded
            requestKeyboardModelSync()
        }
        if modelPreparation.isReady, !downloadedTranscriptionModels.contains(selectedTranscriptionModel) {
            modelPreparation = ModelPreparationState(
                status: "\(selectedTranscriptionModel.shortName) is not downloaded",
                detail: "Select this model again when you want to download it."
            )
        }
    }
    var isTranscriptionModelReady: Bool { modelPreparation.isReady && !isRemovingTranscriptionModel }

    var isRemovingTranscriptionModel = false
    var canRemoveDownloadedModels: Bool {
        !isRemovingTranscriptionModel
            && !modelPreparation.isPreparing
            && !isModelPrewarmInProgress
            && !isRecording
            && !hasMeetingRecordingInProgress
            && !isMeetingTranscribing
            && !voiceNoteLifecycleState.isWorkActive
            && !keyboardSessionState.isWorkflowActive
            && pendingNotepadTranscriptions.isEmpty
            && activeRequest == nil
            && statusText != "Transcribing"
    }
    private var isSelectedModelDownloadSuppressed: Bool {
        MuesliPreferences.manuallyRemovedTranscriptionModel == selectedTranscriptionModel
            && !selectedTranscriptionModel.isDownloaded
    }
    var isOnboardingTestRecording = false
    var isOnboardingTestTranscribing = false
    var onboardingTestInputLevel = 0.0
    var onboardingTestTranscript = ""
    var onboardingTestError: String?
    var isRecording = false
    let voiceNoteLiveState = VoiceNoteLiveState()
    var inputLevel: Double {
        get { voiceNoteLiveState.inputLevel }
        set { voiceNoteLiveState.setInputLevel(newValue) }
    }
    var recordingElapsedTime: TimeInterval {
        get { TimeInterval(voiceNoteLiveState.elapsedSeconds) }
        set { voiceNoteLiveState.setElapsedTime(newValue) }
    }
    var statusText = "Ready"
    var audioInputRouteText = AudioInputRouteManager.currentSnapshot().displayText
    var meetingStatusText = "Ready"
    var lastTranscript = ""
    var liveDictationTranscript: String {
        get { voiceNoteLiveState.transcript }
        set { voiceNoteLiveState.setTranscript(newValue) }
    }
    var voiceNoteHistoryPresentation = VoiceNoteHistoryPresentation.empty
    var dictationHistory: [DictationResult] = [] {
        didSet { publishVoiceNoteHistoryPresentationIfNeeded() }
    }
    var recordingSessions: [RecordingSession] = [] {
        didSet { publishVoiceNoteHistoryPresentationIfNeeded() }
    }
    private(set) var deletedResultSessionIDs = Set<UUID>()
    private(set) var transcriptCache: [UUID: Transcript] = [:]
    var isMeetingRecording: Bool {
        meetingPresentationState.isCapturing
            && meetingLifecycleState.isRecording
            && meetingRecorder != nil
    }
    var isAudioCaptureActive: Bool { isRecording || isMeetingRecording }

    /// Shares downloaded models with the keyboard. Replaceable in tests.
    var syncKeyboardModels: @MainActor () -> Void = { KeyboardSpeechModelSync.sync() }

    private func requestKeyboardModelSync() {
        guard !Self.isUITestingLaunch else { return }
        syncKeyboardModels()
    }

    /// Preparation can write files the keyboard copy needs (Whisper fetches
    /// its tokenizer here), so share again once it finishes.
    func finishModelPreparation(for model: LocalTranscriptionModel) {
        guard selectedTranscriptionModel == model else { return }
        modelPreparationTask = nil
        modelPreparation = ModelPreparationState(
            phase: .ready,
            progress: 1,
            status: "\(model.shortName) ready",
            detail: model.detail
        )
        requestKeyboardModelSync()
        playOnboardingModelReadyCueIfNeeded(for: model)
        AppTelemetry.signal("model_prepare_completed", parameters: ["engine": model.engineIdentifier])
    }

    /// Available in every configuration; the launch-argument check itself
    /// exists only in DEBUG builds.
    private static var isUITestingLaunch: Bool {
        #if DEBUG
        shouldConfigureForUITestingFromLaunchArguments()
        #else
        false
        #endif
    }
    var isMeetingTranscribing: Bool { meetingPresentationState.isProcessing }
    var activeMeetingTitle = "Untitled Meeting"
    var clipboardStatusText: String?
    var showsDictationCopyConfirmation = false
    @ObservationIgnored private var pendingDictationCopyRequestID: UUID?
    var longVoiceNoteCheckpointCount = 0
    var longVoiceNoteAudioIsSecured = false
    var longVoiceNoteDurabilityError: String?
    var presentedLongVoiceNoteSessionID: UUID?

    var activeLongVoiceNoteSession: RecordingSession? {
        guard voiceNoteLifecycleState.isLongFormVisible,
              let session = activeSession,
              session.kind != .meeting,
              session.isLongForm
        else { return nil }
        return session
    }

    var presentedLongVoiceNoteSession: RecordingSession? {
        guard let sessionID = presentedLongVoiceNoteSessionID else { return nil }
        if activeSession?.id == sessionID {
            return activeSession
        }
        return recordingSessions.first(where: { $0.id == sessionID })
            ?? (try? store.activeRecordingSession(id: sessionID))
    }

    var recoverableVoiceNoteSessions: [RecordingSession] {
        recordingSessions.filter { session in
            session.kind != .meeting
                && session.isLongForm
                && [.recording, .transcriptionQueued, .transcribing, .failed].contains(session.phase)
        }
    }

    var hasMeetingRecordingInProgress: Bool {
        meetingPresentationState.isBusy
    }

    var isMeetingRecoveryNeeded: Bool {
        meetingPresentationState.needsRecovery
    }

    var isMeetingCaptureVisible: Bool {
        meetingPresentationState.isCapturing || meetingPresentationState.needsRecovery
    }

    func canStopMeetingCapture(sessionID: UUID) -> Bool {
        if meetingPresentationState == .capturing(sessionID),
           meetingLifecycleState.activeSessionID == sessionID {
            return meetingLifecycleState.acceptsCaptureStopRequest
        }
        return meetingPresentationState == .recovery(sessionID)
    }

    func isActivelyRecordingMeeting(sessionID: UUID) -> Bool {
        isMeetingRecording && activeMeetingSessionID == sessionID
    }

    func meetingNeedsRecovery(sessionID: UUID) -> Bool {
        meetingPresentationState == .recovery(sessionID)
    }

    var activeMeetingSessionID: UUID? {
        meetingPresentationState.sessionID
    }

    var effectiveMeetingStatusText: String {
        if isMeetingRecoveryNeeded {
            "Interrupted — choose Stop to recover the saved audio"
        } else if isMeetingRecording {
            "Recording"
        } else {
            meetingStatusText
        }
    }

    private var persistedRecordingMeetingSession: RecordingSession? {
        recordingSessions.first { session in
            session.kind == .meeting && session.phase == .recording
        }
    }

    private var meetingPresentationState: MeetingPresentationState {
        let runtimeSession = meetingLifecycleState.activeSessionID.flatMap { sessionID in
            recordingSessions.first(where: { $0.id == sessionID && $0.kind == .meeting })
        }
        let recoverySession = runtimeSession == nil ? persistedRecordingMeetingSession : nil
        return MeetingPresentationPolicy.state(for: MeetingPresentationSnapshot(
            runtime: meetingLifecycleState,
            persistedSessionID: runtimeSession?.id ?? recoverySession?.id,
            persistedPhase: runtimeSession?.phase ?? recoverySession?.phase,
            recorderIsPresent: meetingRecorder != nil
        ))
    }

    init(
        store: SharedStore? = nil,
        eventBus: any CrossProcessEventStreaming = DarwinCrossProcessEventBus.shared
    ) {
        MuesliPreferences.migrateKeyboardSessionPreference()
        var fixtureStore = store
        #if DEBUG && targetEnvironment(simulator)
        if fixtureStore == nil,
           ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing"),
           !Set(ProcessInfo.processInfo.arguments).isDisjoint(with: ["--muesli-ui-testing-island-waveform", "--muesli-ui-testing-search-audio"]) {
            // Unsigned simulator UI tests have no app-group entitlement. The
            // Island fixture and its in-app intent dispatcher share this store.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("island-preview-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fixtureStore = SharedStore(containerURL: directory, eventPoster: eventBus)
        }
        #endif
        let boot = AppBootIdentity.startNow()
        let store = (fixtureStore ?? SharedStore(eventPoster: eventBus)).owned(by: boot.id)
        self.store = store
        self.eventBus = eventBus
        self.boot = boot
        historySnapshotLoader = { try store.historySnapshot() }
        readinessPublisher = AppReadinessPublisher(store: store, boot: boot)
        voiceNoteCheckpointStore = VoiceNoteCheckpointStore(store: store)
        ModelBackgroundDownloadService.shared.delegate = self

        #if DEBUG
        let isConfiguringForUITesting = Self.shouldConfigureForUITestingFromLaunchArguments()
        if isConfiguringForUITesting {
            configureForUITesting()
        } else if Self.shouldResetOnboardingFromLaunchArguments() {
            resetOnboardingForTesting()
        }
        #else
        let isConfiguringForUITesting = false
        #endif

        audioRouteObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            KeyboardDiagnosticsLog.record("audioSession.routeChanged", ["reason": String(reason)])
            Task { @MainActor in
                self?.recordCaptureLifecycle("audioSession.routeHandling")
                self?.refreshAudioInputRoute()
            }
        }
        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) else { return }
            let rawReason = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            KeyboardDiagnosticsLog.record("audioSession.interruption", [
                "type": String(type.rawValue), "reason": String(rawReason ?? 0),
                "should_resume": String(shouldResume)
            ])
            Task { @MainActor in
                self?.recordCaptureLifecycle("audioSession.interruptionHandling")
                self?.handleAudioSessionInterruption(
                    type: type,
                    cause: Self.meetingInterruptionCause(for: reason),
                    shouldResume: shouldResume
                )
            }
        }
        screenLockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleScreenLocked() }
        }
        screenUnlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.keyboardMicOffWhenIdle = false }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleLivePreviewMemoryWarning() }
        }
        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recordCaptureLifecycle("audioSession.mediaServicesReset")
                self?.handleAudioServicesReset()
            }
        }
        iCloudRemoteChangesObserver = NotificationCenter.default.addObserver(
            forName: .muesliCKSyncRemoteChanges,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleHistoryRefreshAfterRemoteChanges()
            }
        }
        iCloudSyncProgressObserver = NotificationCenter.default.addObserver(
            forName: .muesliCKSyncProgress,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let progress = notification.userInfo?[MuesliCKSyncNotificationKey.progress]
                    as? MuesliCKSyncProgress else { return }
            Task { @MainActor in
                self?.updateICloudSyncProgress(progress)
            }
        }
        keyboardSessionKeeper.setInputActivityHandler { [weak self] _, isCapturing in
            guard !isCapturing else { return }
            Task { @MainActor [weak self] in
                // Input buffers are proof of live standby. Refresh readiness
                // between segments; metering only ran while recording before.
                self?.publishKeyboardSessionReadyIfAvailable()
            }
        }
        keyboardSessionKeeper.onRecordingFailure = { [weak self] failure in
            Task { @MainActor in
                self?.handleVoiceNoteWriterFailure(failure)
            }
        }
        // This boot is published before anything else runs, so the keyboard never reads an older boot's record as
        // live, and the reconcile below judges requests against a record that already names this process.
        readinessPublisher.start(model: currentReadinessModelState(), mic: currentReadinessMicState())
        reconcileAbandonedRequests(reason: "launch")
        startSharedEventObservation()
        // Adopt a model picked in the keyboard before republishing the app's
        // own selection over it.
        publishKeyboardTypingSettings()
        processPendingKeyboardModelSelection()
        publishKeyboardModelCatalog()
        MeetingLiveActivityActionDispatcher.register { [weak self] sessionID in
            guard let self else { return .unavailable }
            let result = self.stopCaptureFromLiveActivity(sessionID: sessionID)
            if result == .accepted {
                await self.liveActivityController.finishCapturePresentation(sessionID: sessionID)
            }
            return result
        }
        KeyboardMicActionDispatcher.register { [weak self] sessionID in
            guard let self else { return false }
            return await self.turnOffKeyboardMic(sessionID: sessionID)
        }
        ActionButtonCaptureDispatcher.register { [weak self] mode in
            guard let self else { return .unavailable }
            switch mode {
            case .dictation: return await self.toggleActionButtonDictation()
            case .meeting: return await self.toggleActionButtonMeeting()
            }
        }

        refreshAudioInputRoute()
        if !isConfiguringForUITesting {
            refreshHistory()
            recoverLongVoiceNotesIfNeeded(includeKeyboardOrphans: true)
        }
        startupLiveActivityCleanupTask = Task {
            await liveActivityController.endAllActivities(
                detail: "Recovered from interrupted session"
            )
        }
        // A load the last boot never finished is a strike, so a launch loop backs off instead of retrying forever.
        if modelPrewarmHistory.recoverInterruptedLoad(
            modelID: selectedTranscriptionModel.rawValue, currentBoot: boot.id, now: Date()
        ) {
            KeyboardDiagnosticsLog.record("model.loadInterrupted", ["model": selectedTranscriptionModel.rawValue])
            publishReadiness()
        }
        prewarmModelIfNeeded(.launch)
        Task { await keyboardMicActivity.removeOrphanedActivities(liveSessionID: nil) }
        // A saved preference is not a request to activate the microphone at launch.
    }

    deinit {
        readinessPublisher.stop()
        sharedEventObservationTask?.cancel()
        longVoiceNoteRecoveryTask?.cancel()
        if let audioRouteObserver {
            NotificationCenter.default.removeObserver(audioRouteObserver)
        }
        if let audioInterruptionObserver {
            NotificationCenter.default.removeObserver(audioInterruptionObserver)
        }
        if let mediaServicesResetObserver {
            NotificationCenter.default.removeObserver(mediaServicesResetObserver)
        }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let screenLockObserver {
            NotificationCenter.default.removeObserver(screenLockObserver)
        }
        if let screenUnlockObserver {
            NotificationCenter.default.removeObserver(screenUnlockObserver)
        }
        if let iCloudRemoteChangesObserver {
            NotificationCenter.default.removeObserver(iCloudRemoteChangesObserver)
        }
        if let iCloudSyncProgressObserver {
            NotificationCenter.default.removeObserver(iCloudSyncProgressObserver)
        }
    }

    func refreshAudioInputRoute() {
        let text = AudioInputRouteManager.currentSnapshot().displayText
        if text != audioInputRouteText { audioInputRouteText = text }
    }

    private func beginKeyboardMicSession() -> UUID {
        transitionKeyboardSession(.micRequested)
        // micRequested creates ownership synchronously in the lifecycle reducer.
        return keyboardSessionState.micSession.id!
    }

    private func transitionKeyboardSession(_ event: KeyboardSessionEvent) {
        // The session id is gone after `.micStopped`, so name the activity before reducing.
        let sessionID = keyboardMicSession.id
        keyboardSessionState = KeyboardSessionReducer.reduce(keyboardSessionState, event: event)
        publishKeyboardModelCatalog()
        publishReadiness()
        if let sessionID, KeyboardMicActivityPolicy.endsActivity(after: event) {
            Task { await keyboardMicActivity.end(sessionID: sessionID) }
        }
        applyKeyboardMicAutoOff()
    }

    /// Keeps the idle timer and any screen-lock request in step with the session. A hot mic costs battery.
    private func applyKeyboardMicAutoOff() {
        if keyboardMicOffWhenIdle {
            switch KeyboardMicAutoOff.screenOffAction(for: keyboardSessionState) {
            case .turnOffWhenIdle:
                break
            case .turnOffNow:
                keyboardMicOffWhenIdle = false
                turnOffKeyboardMicSoon(reason: "screen_locked")
            case .ignore:
                keyboardMicOffWhenIdle = false
            }
        }
        let delay = KeyboardMicAutoOff.idleDelay(
            for: keyboardSessionState,
            minutes: MuesliPreferences.keyboardMicAutoOffMinutes
        )
        guard let delay else {
            keyboardIdleShutoffTask?.cancel()
            keyboardIdleShutoffTask = nil
            return
        }
        guard keyboardIdleShutoffTask == nil else { return }
        keyboardIdleShutoffTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.keyboardIdleShutoffTask = nil
            guard self.keyboardSessionState.phase == .ready else { return }
            self.turnOffKeyboardMicSoon(reason: "idle")
        }
    }

    private func turnOffKeyboardMicSoon(reason: String) {
        KeyboardDiagnosticsLog.record("keyboard.autoOff", ["reason": reason])
        let sessionID = keyboardMicSession.id
        Task { await turnOffKeyboardMic(sessionID: sessionID) }
    }

    private func handleScreenLocked() {
        switch KeyboardMicAutoOff.screenOffAction(for: keyboardSessionState) {
        case .turnOffNow:
            turnOffKeyboardMicSoon(reason: "screen_locked")
        case .turnOffWhenIdle:
            keyboardMicOffWhenIdle = true
        case .ignore:
            break
        }
    }

    func setKeyboardMicAutoOffMinutes(_ minutes: Int) {
        UserDefaults.standard.set(KeyboardMicAutoOff.resolved(minutes: minutes), forKey: MuesliPreferences.keyboardMicAutoOffMinutesKey)
        keyboardIdleShutoffTask?.cancel()
        keyboardIdleShutoffTask = nil
        applyKeyboardMicAutoOff()
    }

    @discardableResult
    private func transitionMeetingLifecycle(_ event: MeetingLifecycleEvent) -> Bool {
        let previousState = meetingLifecycleState
        let transition = MeetingLifecycleReducer.transition(previousState, event: event)
        meetingLifecycleState = transition.state
        if transition.accepted {
            historySnapshotGeneration &+= 1
            publishKeyboardModelCatalog()
        }
        if !transition.accepted {
            AppTelemetry.failure(
                "meeting_lifecycle_transition_rejected",
                domain: .stateMachine,
                stage: "meeting_lifecycle",
                reason: "invalid_transition",
                parameters: [
                    "from_phase": previousState.phase.telemetryName,
                    "event": event.telemetryName,
                ]
            )
        }
        return transition.accepted
    }

    private func transitionVoiceNoteLifecycle(_ event: VoiceNoteLifecycleEvent) -> Bool {
        let previousState = voiceNoteLifecycleState
        let transition = VoiceNoteLifecycleReducer.transition(previousState, event: event)
        voiceNoteLifecycleState = transition.state
        if transition.accepted {
            historySnapshotGeneration &+= 1
            publishKeyboardModelCatalog()
        }
        if !transition.accepted {
            AppTelemetry.failure(
                "voice_note_lifecycle_transition_rejected",
                domain: .stateMachine,
                stage: "voice_note_lifecycle",
                reason: "invalid_transition",
                parameters: [
                    "from_phase": previousState.phase.telemetryName,
                    "event": event.telemetryName,
                ]
            )
        }
        return transition.accepted
    }

    private func prepareVoiceNoteLifecycleForPersistedRetry(sessionID: UUID) -> Bool {
        guard !voiceNoteLifecycleState.isWorkActive else { return false }
        guard let previousSessionID = voiceNoteLifecycleState.activeSessionID,
              previousSessionID != sessionID
        else { return true }
        return transitionVoiceNoteLifecycle(.finished(previousSessionID))
    }

    private func beginVoiceNoteLifecycle(
        sessionID: UUID,
        requestID: UUID,
        threshold: Int?
    ) -> Bool {
        voiceNoteLifecycleRunner?.cancelAll()
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(sessionID: sessionID, requestID: requestID)
        guard transitionVoiceNoteLifecycle(.recordingStarted(sessionID)) else {
            voiceNoteLifecycleRunner = nil
            return false
        }
        longVoiceNoteCheckpointCount = 0
        longVoiceNoteAudioIsSecured = false
        longVoiceNoteDurabilityError = nil

        guard let threshold else { return true }
        let recordingScheduleTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let startedAt = clock.now
            var schedule = VoiceNoteRecordingSchedule(thresholdSeconds: threshold)
            while !Task.isCancelled {
                let deadline = startedAt.advanced(by: .seconds(schedule.nextDeadlineSeconds))
                do {
                    try await clock.sleep(until: deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                for event in schedule.consumeNextDeadline() {
                    guard !Task.isCancelled,
                          self.voiceNoteLifecycleRunner?.sessionID == sessionID,
                          self.isRecording
                    else { return }
                    switch event {
                    case .checkpoint:
                        await self.rotateActiveVoiceNoteCheckpoint(sessionID: sessionID)
                    case .activateLongForm:
                        await self.activateLongVoiceNote(sessionID: sessionID)
                    }
                }
            }
        }
        voiceNoteLifecycleRunner?.recordingScheduleTask = recordingScheduleTask
        return true
    }

    private func stopVoiceNoteRecordingTasks(sessionID: UUID) {
        guard voiceNoteLifecycleRunner?.sessionID == sessionID else { return }
        voiceNoteLifecycleRunner?.recordingScheduleTask?.cancel()
        voiceNoteLifecycleRunner?.recordingScheduleTask = nil
    }

    private func finishVoiceNoteLifecycle(sessionID: UUID) {
        guard voiceNoteLifecycleRunner?.sessionID == sessionID else { return }
        if voiceNoteLifecycleState.activeSessionID == sessionID {
            guard transitionVoiceNoteLifecycle(.finished(sessionID)) else { return }
        } else if voiceNoteLifecycleState.activeSessionID != nil {
            return
        }
        voiceNoteLifecycleRunner?.cancelAll()
        voiceNoteLifecycleRunner = nil
        longVoiceNoteCheckpointCount = 0
        longVoiceNoteAudioIsSecured = false
        longVoiceNoteDurabilityError = nil
    }

    private var voiceNoteRequestOwnership: VoiceNoteRequestOwnership {
        VoiceNoteRequestOwnership(
            requestID: voiceNoteLifecycleRunner?.requestID
                ?? activeSession?.requestID
                ?? activeRequest?.id,
            isWorkActive: voiceNoteLifecycleState.isWorkActive
                || isRecording
                || activeRequest != nil
        )
    }

    private func isCurrentVoiceNoteLifecycle(
        sessionID: UUID,
        requestID: UUID,
        runnerID: UUID
    ) -> Bool {
        voiceNoteLifecycleRunner?.id == runnerID
            && voiceNoteLifecycleRunner?.sessionID == sessionID
            && voiceNoteLifecycleRunner?.requestID == requestID
            && voiceNoteLifecycleState.activeSessionID == sessionID
    }

    @discardableResult
    private func rejectConflictingKeyboardCommand(
        requestID: UUID,
        action: DictationCommandAction
    ) -> Bool {
        let hasMeetingConflict = hasMeetingRecordingInProgress
        let hasVoiceNoteConflict = !voiceNoteRequestOwnership.accepts(requestID: requestID)
        guard hasMeetingConflict || hasVoiceNoteConflict else { return false }

        let message = hasMeetingConflict
            ? "Finish the active meeting first"
            : "Finish the active voice note first"
        saveKeyboardHandoff(requestID: requestID, phase: .failed, message: message)
        if let pendingRequest = try? store.pendingRequest(), pendingRequest.id == requestID {
            try? store.clearPendingRequest(matching: requestID)
        }
        saveKeyboardRuntimeStatus(
            isActive: false,
            activeRequestID: nil,
            phase: .failed,
            message: message
        )
        AppTelemetry.failure(
            "keyboard_dictation_rejected",
            domain: .keyboardSession,
            stage: "voice_note_ownership",
            reason: hasMeetingConflict ? "active_meeting" : "active_voice_note",
            parameters: ["action": action.rawValue]
        )
        return true
    }

    private func voiceNoteFailureReason(for error: Error) -> VoiceNoteTranscriptionFailureReason {
        if let captureFailure = error as? VoiceNoteCaptureFailure {
            return captureFailure.failureReason
        }
        if error is VoiceNoteCheckpointStore.StoreError {
            return .checkpointFailure
        }
        if error is VoiceNoteRetryError {
            return .timeout
        }
        return .engineFailure
    }

    private func hasRecoverableAudio(for session: RecordingSession) async -> Bool {
        if session.hasDurableAudioCheckpoint {
            return true
        }
        guard let audioFileName = session.audioFileName,
              let audioURL = try? store.audioFileURL(fileName: audioFileName)
        else { return false }
        return await voiceNoteCheckpointStore.isReadableAudio(at: audioURL)
    }

    private func persistVoiceNoteFailure(
        _ session: RecordingSession,
        reason: VoiceNoteTranscriptionFailureReason,
        message: String,
        unavailableAudioMessage: String? = nil
    ) async -> RecordingSession {
        let audioIsRecoverable = (session.isLongForm || session.protectedAudioUntilTranscriptCompletes)
            ? await hasRecoverableAudio(for: session)
            : false
        let resolvedMessage = session.isLongForm && !audioIsRecoverable
            ? unavailableAudioMessage ?? message
            : message
        var failedSession = VoiceNoteFailureSessionPolicy.prepare(
            session,
            reason: reason,
            message: resolvedMessage,
            hasRecoverableAudio: audioIsRecoverable
        )
        cleanupNonRetainedAudio(for: &failedSession)
        try? store.saveSession(failedSession)
        settleVoiceNoteLifecycleAfterFailure(failedSession)
        return failedSession
    }

    private func settleVoiceNoteLifecycleAfterFailure(_ session: RecordingSession) {
        if VoiceNoteCheckpointRetentionPolicy.shouldDeleteCheckpoints(for: session) {
            let checkpointStore = voiceNoteCheckpointStore
            Task {
                try? await checkpointStore.delete(sessionID: session.id)
            }
        }
        switch VoiceNoteFailureLifecycleDisposition.resolve(for: session) {
        case .retryable:
            if case .failedRetryable(let activeID) = voiceNoteLifecycleState.phase,
               activeID == session.id {
                return
            }
            guard transitionVoiceNoteLifecycle(.transcriptionFailed(session.id)) else { return }
        case .finished:
            finishVoiceNoteLifecycle(sessionID: session.id)
        }
    }

    private func rotateActiveVoiceNoteCheckpoint(sessionID: UUID) async {
        guard let runner = voiceNoteLifecycleRunner,
              runner.sessionID == sessionID,
              activeSession?.id == sessionID,
              activeSession?.longFormThresholdSeconds != nil,
              isRecording
        else { return }

        let checkpoint = keyboardSessionKeeper.rotateSegmentCheckpoint()
            ?? realtimeDictationRecorder?.rotateChunk()
        guard let checkpoint else { return }

        do {
            let manifest = try await voiceNoteCheckpointStore.record(checkpoint, sessionID: sessionID)
            guard isCurrentVoiceNoteLifecycle(
                sessionID: sessionID,
                requestID: runner.requestID,
                runnerID: runner.id
            ),
            voiceNoteLifecycleState.isRecording,
            isRecording,
            var securedSession = activeSession,
            securedSession.id == sessionID
            else { return }
            longVoiceNoteCheckpointCount = manifest.entries.count
            longVoiceNoteAudioIsSecured = !manifest.entries.isEmpty
            if longVoiceNoteAudioIsSecured {
                securedSession.hasDurableAudioCheckpoint = true
                activeSession = securedSession
                try? store.saveSession(securedSession)
            }
        } catch {
            handleVoiceNoteWriterFailure(.checkpointWrite)
        }
    }

    private func activateLongVoiceNote(sessionID: UUID) async {
        guard let runner = voiceNoteLifecycleRunner,
              runner.sessionID == sessionID,
              case .recordingShort(let initialStateSessionID) = voiceNoteLifecycleState.phase,
              initialStateSessionID == sessionID,
              isRecording
        else { return }

        guard isCurrentVoiceNoteLifecycle(
            sessionID: sessionID,
            requestID: runner.requestID,
            runnerID: runner.id
        ),
        case .recordingShort(let currentStateSessionID) = voiceNoteLifecycleState.phase,
        currentStateSessionID == sessionID,
        isRecording,
        let session = activeSession,
        session.id == sessionID
        else { return }

        guard longVoiceNoteAudioIsSecured,
              session.hasDurableAudioCheckpoint
        else {
            handleVoiceNoteWriterFailure(.checkpointRotation)
            return
        }
        _ = promoteActiveVoiceNoteToLongForm(sessionID: sessionID)
    }

    @discardableResult
    private func promoteActiveVoiceNoteToLongForm(sessionID: UUID) -> RecordingSession? {
        guard let runner = voiceNoteLifecycleRunner,
              runner.sessionID == sessionID,
              isRecording,
              var session = activeSession,
              session.id == sessionID
        else { return nil }

        switch voiceNoteLifecycleState.phase {
        case .recordingShort(let activeID) where activeID == sessionID:
            guard transitionVoiceNoteLifecycle(.longFormActivated(sessionID)) else { return nil }
        case .recordingLongProtected(let activeID) where activeID == sessionID:
            break
        default:
            return nil
        }

        let isFirstActivation = !session.isLongForm
        let startedAsNotepad = session.scratchpadText != nil
        session.isLongForm = true
        session.longFormActivatedAt = session.longFormActivatedAt
            ?? (startedAsNotepad ? session.startedAt ?? .now : .now)
        // A Notepad is a text document assembled from transient dictated
        // bursts. Duration-based long voice notes retain their continuous
        // recording because playback is part of that mode's contract.
        session.keepsAudioRecording = !startedAsNotepad
        session.protectedAudioUntilTranscriptCompletes = session.hasDurableAudioCheckpoint
        session.lastTranscriptionFailureReason = nil
        activeSession = session
        try? store.saveSession(session)

        guard isFirstActivation else { return session }
        if session.kind == .quickDictation {
            presentedLongVoiceNoteSessionID = session.id
        }
        if session.hasDurableAudioCheckpoint {
            statusText = "Audio saved locally"
            var parameters = voiceNoteTelemetryParameters(
                session: session,
                checkpointCount: longVoiceNoteCheckpointCount
            )
            parameters["checkpoint_kind"] = "first_protected"
            AppTelemetry.contextualSignal(
                "long_voice_note_audio_checkpoint_saved",
                parameters: parameters
            )
        }
        AppTelemetry.contextualSignal(
            "long_voice_note_activated",
            parameters: voiceNoteTelemetryParameters(
                session: session,
                checkpointCount: longVoiceNoteCheckpointCount
            )
        )

        let durabilityDetail = session.hasDurableAudioCheckpoint
            ? "Audio protected locally"
            : "Securing audio"
        Task {
            await liveActivityController.update(
                phase: startedAsNotepad ? "Notepad" : "Long voice note",
                detail: durabilityDetail,
                session: session
            )
        }
        return session
    }

    private func handleVoiceNoteWriterFailure(_ failure: CheckpointingAudioWriterFailure) {
        guard isRecording, var session = activeSession, session.kind != .meeting else { return }
        if failure == .continuousWrite {
            longVoiceNoteAudioIsSecured = session.hasDurableAudioCheckpoint
        } else {
            longVoiceNoteAudioIsSecured = false
            session.hasDurableAudioCheckpoint = false
        }
        longVoiceNoteDurabilityError = "Audio could not be saved reliably. The recording was stopped."
        activeSession = session
        AppTelemetry.failure(
            "long_voice_note_checkpoint_failed",
            domain: .audio,
            stage: "checkpoint_write",
            reason: String(describing: failure),
            parameters: voiceNoteTelemetryParameters(
                session: session,
                checkpointCount: longVoiceNoteCheckpointCount
            )
        )
        handleVoiceNoteRecordingInterruption(
            message: longVoiceNoteDurabilityError ?? "Audio save failed",
            cause: .checkpointFailure
        )
    }

    private static func meetingInterruptionCause(
        for reason: AVAudioSession.InterruptionReason?
    ) -> MeetingAudioInterruptionCause {
        switch reason {
        case .routeDisconnected: .routeDisconnected
        case .builtInMicMuted: .microphoneMuted
        case .none, .default, .appWasSuspended: .system
        @unknown default: .system
        }
    }

    private func handleAudioSessionInterruption(
        type: AVAudioSession.InterruptionType,
        cause: MeetingAudioInterruptionCause,
        shouldResume: Bool
    ) {
        if meetingLifecycleState.isRecordingVisible || meetingRecorder != nil {
            if type == .ended {
                resumeMeetingCaptureAfterInterruptionIfNeeded(
                    cause: cause,
                    shouldResume: shouldResume
                )
                return
            }
            switch MeetingAudioInterruptionPolicy.disposition(for: cause) {
            case .keepCaptureAlive:
                AppTelemetry.signal(
                    "meeting_audio_interruption_began",
                    parameters: ["cause": cause.rawValue]
                )
            case .finalizeForRecovery:
                handleMeetingRecordingInterruption(
                    message: "Meeting recording was interrupted by the system",
                    cause: cause
                )
            }
            return
        }
        guard type == .began else { return }
        handleVoiceNoteRecordingInterruption(
            message: "Recording was interrupted by the system",
            cause: .interrupted
        )
    }

    private func handleAudioServicesReset() {
        if meetingLifecycleState.isRecordingVisible || meetingRecorder != nil {
            handleMeetingRecordingInterruption(
                message: "Audio services restarted during the meeting",
                cause: .system
            )
            return
        }
        handleVoiceNoteRecordingInterruption(
            message: "Audio services restarted",
            cause: .interrupted
        )
    }

    private func handleMeetingRecordingInterruption(
        message: String,
        cause: MeetingAudioInterruptionCause
    ) {
        guard let session = activeSession ?? persistedRecordingMeetingSession,
              session.kind == .meeting
        else {
            reconcileMeetingRuntime(reason: "audio_interruption_without_session")
            return
        }

        meetingStatusText = message
        AppTelemetry.failure(
            "meeting_recording_interrupted",
            domain: .meeting,
            stage: "audio_interruption",
            reason: cause.rawValue
        )
        if meetingLifecycleState.isStarting(sessionID: session.id) {
            _ = stopMeetingStartup(session)
        } else {
            stopMeetingRecording(queueForTranscription: false)
        }
    }

    private func resumeMeetingCaptureAfterInterruptionIfNeeded(
        cause: MeetingAudioInterruptionCause,
        shouldResume: Bool
    ) {
        guard meetingLifecycleState.isRecording,
              let meetingRecorder
        else { return }
        do {
            let didResume = try meetingRecorder.resumeIfNeeded()
            guard didResume else {
                stopMeetingRecording(queueForTranscription: false)
                return
            }
            AppTelemetry.signal(
                "meeting_recording_resumed_after_interruption",
                parameters: [
                    "cause": cause.rawValue,
                    "system_should_resume": shouldResume ? "true" : "false",
                ]
            )
        } catch {
            AppTelemetry.failure(
                "meeting_recording_resume_failed",
                domain: .audio,
                stage: "interruption_resume",
                error: error,
                reason: cause.rawValue
            )
            stopMeetingRecording(queueForTranscription: false)
        }
    }

    private func handleVoiceNoteRecordingInterruption(
        message: String,
        cause: VoiceNoteRecordingTerminationCause
    ) {
        guard isRecording,
              var session = activeSession,
              session.kind != .meeting,
              let requestID = session.requestID
        else { return }

        if let threshold = session.longFormThresholdSeconds,
           currentRecordingElapsedTime() >= Double(threshold),
           let promotedSession = promoteActiveVoiceNoteToLongForm(sessionID: session.id) {
            session = promotedSession
        }
        session.lastTranscriptionFailureReason = cause.failureReason
        session.errorMessage = message
        activeSession = session
        try? store.saveSession(session)
        stopRecording(requestID: requestID)
    }

    func recoverLongVoiceNotesIfNeeded(includeKeyboardOrphans: Bool = false) {
        guard longVoiceNoteRecoveryTask == nil else { return }
        longVoiceNoteRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await recoverLongVoiceNotesOnLaunch(includeKeyboardOrphans: includeKeyboardOrphans)
            longVoiceNoteRecoveryTask = nil
        }
    }

    func dismissLongVoiceNote() {
        guard !isRecording || activeSession?.id != presentedLongVoiceNoteSessionID else { return }
        presentedLongVoiceNoteSessionID = nil
    }

    func openLongVoiceNote(_ session: RecordingSession) {
        guard session.kind != .meeting, session.isLongForm else { return }
        presentedLongVoiceNoteSessionID = session.id
    }

    func openLongVoiceNoteSettings() {
        inputSettingsNavigationRequestID = UUID()
        settingsNavigationRequestID = UUID()
    }

    /// `includeKeyboardOrphans` is true only at launch, when no dictation of this boot can be in progress: any
    /// keyboard dictation still recording or transcribing then belongs to a boot that is gone, and its audio is
    /// kept for retry instead of being lost.
    private func recoverLongVoiceNotesOnLaunch(includeKeyboardOrphans: Bool = false) async {
        let inventoryResult = VoiceNoteRecoveryInventory.load {
            try store.recordingSessions()
        }
        let sessions: [RecordingSession]
        switch inventoryResult {
        case .success(let inventory):
            sessions = inventory.sessions
        case .failure(let error):
            AppTelemetry.failure(
                "long_voice_note_recovery_inventory_failed",
                domain: .persistence,
                stage: "load_sessions",
                error: error
            )
            return
        }
        let sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let validIDs = Set(sessions.map(\.id))
        if let checkpointIDs = try? await voiceNoteCheckpointStore.checkpointSessionIDs() {
            for sessionID in checkpointIDs {
                let session = sessionsByID[sessionID]
                if !validIDs.contains(sessionID)
                    || VoiceNoteCheckpointRetentionPolicy.shouldDeleteCheckpoints(for: session) {
                    try? await voiceNoteCheckpointStore.delete(sessionID: sessionID)
                }
            }
        }

        var didChange = false
        for original in sessions where original.kind != .meeting {
            if original.audioFileName == nil,
               !original.protectedAudioUntilTranscriptCompletes {
                continue
            }
            let isCheckpointArmedRecording = original.phase == .recording
                && original.longFormThresholdSeconds != nil
            let isOrphanedKeyboardDictation = includeKeyboardOrphans
                && original.kind == .keyboardDictation
                && [.recording, .transcriptionQueued, .transcribing].contains(original.phase)
            // Imported and stopped quick notes also own protected audio. Recover them
            // without changing their destination or presenting the long-form UI.
            guard original.isLongForm || isCheckpointArmedRecording || isOrphanedKeyboardDictation
                    || original.protectedAudioUntilTranscriptCompletes else { continue }
            guard [.recording, .transcriptionQueued, .transcribing, .failed].contains(original.phase),
                  voiceNoteLifecycleRunner?.sessionID != original.id,
                  original.phase != .failed || original.longFormRecoveryValidatedAt == nil
            else { continue }

            var session = original
            if isCheckpointArmedRecording || isOrphanedKeyboardDictation {
                session.isLongForm = true
                session.longFormActivatedAt = session.longFormActivatedAt ?? .now
            }
            let recoveredManifest = try? await voiceNoteCheckpointStore.salvageTrailingCheckpoint(
                sessionID: session.id
            )
            session.hasDurableAudioCheckpoint = !(recoveredManifest?.entries.isEmpty ?? true)
            if session.phase == .recording || session.phase == .transcribing {
                session.phase = .failed
                session.lastTranscriptionFailureReason = .interrupted
                session.errorMessage = "Your audio is safe. Transcription needs to be retried."
            }

            var hasAudio = false
            if let fileName = session.audioFileName,
               let audioURL = try? store.audioFileURL(fileName: fileName) {
                hasAudio = await voiceNoteCheckpointStore.isReadableAudio(at: audioURL)
                if !hasAudio,
                   (try? await voiceNoteCheckpointStore.reconstructAudio(
                       sessionID: session.id,
                       destinationURL: audioURL
                   )) != nil {
                    hasAudio = true
                }
            }

            if hasAudio {
                session.phase = .failed
                session.protectedAudioUntilTranscriptCompletes = true
                session.errorMessage = "Your audio is safe. We couldn't finish transcribing this note."
                AppTelemetry.contextualSignal(
                    "long_voice_note_recovered_on_launch",
                    parameters: voiceNoteTelemetryParameters(session: session)
                )
            } else {
                session.phase = .failed
                session.protectedAudioUntilTranscriptCompletes = false
                session.hasDurableAudioCheckpoint = false
                session.lastTranscriptionFailureReason = .audioUnavailable
                session.errorMessage = "The saved audio is unavailable."
                session.audioFileName = nil
                try? await voiceNoteCheckpointStore.delete(sessionID: session.id)
            }
            session.longFormRecoveryValidatedAt = .now
            try? store.saveSession(session)
            didChange = true
        }
        if didChange {
            requestHistoryRefresh()
        }
    }

    private func voiceNoteTelemetryParameters(
        session: RecordingSession?,
        checkpointCount: Int? = nil
    ) -> [String: String] {
        guard let session else { return [:] }
        let duration = max(0, session.duration ?? currentRecordingElapsedTime())
        let durationBucket: String
        switch duration {
        case ..<60: durationBucket = "under_60"
        case ..<120: durationBucket = "60_119"
        case ..<300: durationBucket = "120_299"
        case ..<600: durationBucket = "300_599"
        default: durationBucket = "600_plus"
        }
        var parameters = [
            "source": session.kind == .keyboardDictation ? "keyboard" : "in_app",
            "duration_bucket": durationBucket,
            "threshold_seconds": "\(session.longFormThresholdSeconds ?? 0)",
            "threshold_bucket": thresholdTelemetryBucket(session.longFormThresholdSeconds),
            "engine": session.engineIdentifier ?? selectedTranscriptionModel.engineIdentifier,
            "retry_count": "\(session.transcriptionRetryCount)",
            "timeout": session.lastTranscriptionFailureReason == .timeout ? "true" : "false",
        ]
        if let checkpointCount {
            parameters["checkpoint_count"] = "\(checkpointCount)"
        }
        return parameters
    }

    private func thresholdTelemetryBucket(_ threshold: Int?) -> String {
        switch threshold ?? 0 {
        case ...30: "30"
        case ...60: "31_60"
        case ...120: "61_120"
        case ...300: "121_300"
        default: "301_600"
        }
    }

    private func configuredLongVoiceNoteThreshold() -> Int? {
        guard MuesliPreferences.longVoiceNoteModeEnabled else { return nil }
        #if DEBUG
        let prefix = "--muesli-long-note-threshold-seconds="
        if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) }),
           let injected = Int(argument.dropFirst(prefix.count)),
           (1...600).contains(injected) {
            return injected
        }
        #endif
        return MuesliPreferences.longVoiceNoteThresholdSeconds
    }

    @discardableResult
    private func beginMeetingLifecycle(
        sessionID: UUID,
        event: MeetingLifecycleEvent,
        operationID: UUID = UUID()
    ) -> Bool {
        guard transitionMeetingLifecycle(event) else { return false }
        meetingLifecycleRunner?.cancelAll()
        meetingLifecycleRunner = MeetingLifecycleRunner(id: operationID, sessionID: sessionID)
        return true
    }

    private func setMeetingStartupTask(_ task: Task<Void, Never>, sessionID: UUID) {
        guard meetingLifecycleRunner?.sessionID == sessionID else {
            task.cancel()
            return
        }
        meetingLifecycleRunner?.startupTask = task
    }

    private func setMeetingFinalizationTask(_ task: Task<Void, Never>, sessionID: UUID) {
        guard meetingLifecycleRunner?.sessionID == sessionID else {
            task.cancel()
            return
        }
        meetingLifecycleRunner?.finalizationTask = task
    }

    @discardableResult
    private func cancelMeetingLifecycle(sessionID: UUID) -> Bool {
        guard meetingLifecycleRunner?.sessionID == sessionID || meetingLifecycleState.activeSessionID == sessionID else {
            return false
        }
        guard transitionMeetingLifecycle(.cancelRequested(sessionID)) else { return false }
        meetingLifecycleRunner?.cancelAll()
        return true
    }

    @discardableResult
    private func finishMeetingLifecycle(sessionID: UUID) -> Bool {
        guard meetingLifecycleRunner?.sessionID == sessionID || meetingLifecycleState.activeSessionID == sessionID else {
            return false
        }
        guard transitionMeetingLifecycle(.finished(sessionID)) else { return false }
        meetingLifecycleRunner?.cancelAll()
        meetingLifecycleRunner = nil
        if activeSession?.kind == .meeting, activeSession?.id == sessionID {
            activeSession = nil
        }
        resumeKeyboardSessionKeeperIfNeeded()
        return true
    }

    private func isCurrentMeetingLifecycle(sessionID: UUID, operationID: UUID? = nil) -> Bool {
        meetingLifecycleState.activeSessionID == sessionID
            && !meetingLifecycleState.isCancelling
            && meetingLifecycleRunner?.sessionID == sessionID
            && (operationID == nil || meetingLifecycleRunner?.id == operationID)
    }

    private func ensureMeetingLifecycleActive(sessionID: UUID, operationID: UUID? = nil) throws {
        try Task.checkCancellation()
        guard isCurrentMeetingLifecycle(sessionID: sessionID, operationID: operationID) else {
            throw CancellationError()
        }
    }

    func handleOpenURL(_ url: URL) {
        if url.isFileURL { receiveAudioFile(url); return }
        if url.scheme == MuesliAppConstants.urlScheme, url.host == "copy-dictation",
           let requestID = UUID(uuidString: url.lastPathComponent) {
            pendingDictationCopyRequestID = requestID
            copyPendingDictationIfActive()
            return
        }
        if url.scheme == MuesliAppConstants.urlScheme, url.host == MuesliAppConstants.prepareHost {
            beginPrepareTrip()
            return
        }
        // "Open Muesli" from a stalled keyboard needs nothing but the app in front.
        if url.scheme == MuesliAppConstants.urlScheme, url.host == MuesliAppConstants.openHost {
            reconcileAbandonedRequests(reason: "open")
            return
        }
        #if DEBUG
        if handleDebugURL(url) {
            return
        }
        #endif

        if handleSyncBridgeURL(url) {
            return
        }

        if handleSettingsURL(url) {
            return
        }

        if url.scheme == MuesliAppConstants.urlScheme, url.host == MuesliAppConstants.meetingHost,
           let sessionID = UUID(uuidString: url.lastPathComponent) {
            meetingNavigationRequestID = sessionID
            return
        }

        guard url.scheme == MuesliAppConstants.urlScheme,
              url.host == MuesliAppConstants.dictateHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == MuesliAppConstants.requestQueryItem })?.value,
              let requestID = UUID(uuidString: value)
        else { return }

        let action = components.queryItems?.first(where: { $0.name == MuesliAppConstants.actionQueryItem })?.value
            ?? MuesliAppConstants.startAction
        let observedCommand = try? store.pendingCommand()
        defer {
            if let command = observedCommand, command.requestID == requestID,
               command.action.rawValue == action {
                try? store.clearPendingCommand(ifMatching: command)
            }
        }
        // Delayed Stop/Cancel links cannot mutate snapshots for a new owner.
        if action != MuesliAppConstants.startAction,
           (try? store.keyboardHandoffState().requestID) != requestID { return }
        if action == MuesliAppConstants.cancelAction {
            guard !rejectConflictingKeyboardCommand(requestID: requestID, action: .cancel) else {
                return
            }
            saveKeyboardHandoff(
                requestID: requestID,
                phase: .cancelled,
                message: "Cancelled"
            )
            cancelRecording(requestID: requestID, source: .keyboardCommand)
            return
        }
        if action == MuesliAppConstants.stopAction {
            guard !rejectConflictingKeyboardCommand(requestID: requestID, action: .stop) else {
                return
            }
            saveKeyboardHandoff(
                requestID: requestID,
                phase: .stopAcknowledged,
                message: "Stopping"
            )
            stopRecording(requestID: requestID)
            return
        }

        guard !rejectConflictingKeyboardCommand(requestID: requestID, action: .start) else {
            return
        }

        let pendingRequest = try? store.pendingRequest()
        let request = pendingRequest?.id == requestID
            ? pendingRequest!
            : DictationRequest(id: requestID)
        if refreshActiveKeyboardRequestIfNeeded(request) {
            return
        }
        if recoverKeyboardRequestIfNeeded(request) {
            return
        }
        startRecording(for: request, source: "keyboard")
    }

    func recordCaptureLifecycle(_ event: String) {
        KeyboardDiagnosticsLog.record(event, [
            "active_request": activeRequest?.id.uuidString ?? "none",
            "session": activeSession?.id.uuidString ?? "none",
            "startup": String(recordingStartupInProgress),
            "recording": String(isRecording),
            "app_state": String(UIApplication.shared.applicationState.rawValue),
            "protected_data": String(UIApplication.shared.isProtectedDataAvailable),
            "mic_generation": keyboardMicSession.generation.uuidString
        ])
    }

    func toggleActionButtonDictation() async -> ActionButtonDictationResult {
        guard !recordingStartupInProgress else { return .busy("Muesli is starting the microphone.") }
        if let startupLiveActivityCleanupTask {
            await startupLiveActivityCleanupTask.value
            self.startupLiveActivityCleanupTask = nil
        }

        if isRecording {
            guard isKeyboardHandoffActive, let requestID = activeRequest?.id,
                  let session = activeSession, ActionButtonCaptureSource.isActionButton(session.source) else {
                return .busy("Finish the current voice note or meeting before starting Action Button dictation.")
            }
            stopRecording(requestID: requestID)
            guard !isRecording else { return .failed("Muesli could not stop this recording. Try again.") }
            AppTelemetry.signal("action_button_dictation_stopped")
            return .stopped(sessionID: session.id)
        }

        guard !hasMeetingRecordingInProgress,
              !voiceNoteLifecycleState.isWorkActive,
              statusText != "Transcribing",
              !isRemovingTranscriptionModel
        else {
            return .busy("Muesli is still finishing another recording.")
        }

        let request = DictationRequest(sourceBundleIdentifier: "muesli.action-button")
        do { try store.claimRequest(request) }
        catch SharedStoreError.requestInProgress { return .busy("Finish the current dictation first.") }
        catch { return .failed(error.localizedDescription) }
        let outcome = await withCheckedContinuation { continuation in
            startRecording(
                for: request,
                source: ActionButtonCaptureSource.clipboard,
                requiresLiveActivity: true
            ) { outcome in
                continuation.resume(returning: outcome)
            }
        }

        switch outcome {
        case .started:
            guard let sessionID = activeSession?.id else { return .failed("The recording did not start.") }
            guard let activityID = await liveActivityController.activeIdentifier(for: sessionID) else {
                stopRecording(requestID: request.id)
                return .failed(ActionButtonCaptureFailure.liveActivityUnavailable.localizedDescription)
            }
            AppTelemetry.signal("action_button_dictation_started")
            return .started(sessionID: sessionID, activityID: activityID)
        case .failed(let message):
            return .failed(message)
        }
    }

    func toggleActionButtonMeeting() async -> ActionButtonDictationResult {
        if let startupLiveActivityCleanupTask {
            await startupLiveActivityCleanupTask.value
            self.startupLiveActivityCleanupTask = nil
        }
        if isMeetingRecording, let session = activeSession {
            guard session.source == "action_button" else {
                return .busy("Finish the current meeting before using the Action Button.")
            }
            guard stopCurrentMeetingRecording(),
                  let saved = try? store.recordingSession(id: session.id),
                  saved.endedAt != nil, saved.phase != .failed else {
                return .failed(meetingStatusText)
            }
            return .stopped(sessionID: session.id)
        }
        guard !recordingStartupInProgress else {
            return .busy("Muesli is starting the microphone.")
        }
        guard !hasMeetingRecordingInProgress, !isRecording,
              !voiceNoteLifecycleState.isWorkActive, !isMeetingTranscribing else {
            return .busy("Muesli is still finishing another recording.")
        }
        guard selectedTranscriptionModel.isDownloaded else {
            return .failed("Finish downloading your transcription model in Muesli first.")
        }
        guard let sessionID = startMeetingRecording(requiresLiveActivity: true) else {
            return .failed("Muesli could not start a meeting. Open the app and try again.")
        }
        // Wait for actual capture, not just creation of the meeting row.
        await meetingLifecycleRunner?.startupTask?.value
        guard isMeetingRecording, activeSession?.id == sessionID else {
            return .failed(meetingStatusText)
        }
        guard let activityID = await liveActivityController.activeIdentifier(for: sessionID) else {
            if activeSession?.id == sessionID {
                _ = stopCurrentMeetingRecording()
            }
            return .failed(ActionButtonCaptureFailure.liveActivityUnavailable.localizedDescription)
        }
        return .started(sessionID: sessionID, activityID: activityID)
    }

    func actionButtonTestOutput(sessionID: UUID, mode: ActionButtonCaptureMode) -> ActionButtonTestOutput {
        guard let session = try? store.recordingSession(id: sessionID) else {
            return .init(title: "Waiting for the recording", detail: "Your test result will appear here.")
        }
        if session.phase == .failed || session.phase == .cancelled {
            return .init(title: "Let's try that again", detail: session.errorMessage ?? "The recording was cancelled.", isFailure: true)
        }
        if mode == .meeting, session.endedAt != nil, session.phase != .recording {
            return .init(title: "Meeting note saved", detail: "Saved in Meetings. Transcription and your summary may still be processing.", text: session.title ?? "Untitled Meeting", isComplete: true)
        }
        if mode == .dictation, let requestID = session.requestID,
           let result = try? store.result(for: requestID) {
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .init(title: "No words picked up", detail: "Try again with a few spoken words, then hold the Action Button to stop.", isFailure: true)
            }
            let handoff = try? store.keyboardHandoffState()
            let detail: String
            if handoff?.requestID == requestID, handoff?.phase == .inserted {
                detail = handoff?.message == "Copied to clipboard" ? "Copied to clipboard. Paste it wherever you need it." : "Inserted through the Muesli keyboard."
            } else if handoff?.requestID == requestID, handoff?.phase == .copyRequired {
                detail = "Saved in Voice Notes. Tap Open to copy in the Island, then return to your app and paste."
            } else {
                detail = "Your transcript is saved in Voice Notes. If the keyboard is active, it can insert this text."
            }
            return .init(title: "Your words, ready", detail: detail, text: result.text, isComplete: true)
        }
        return .init(title: "Turning voice into text", detail: "Your recording has stopped. Keep Muesli open while your test finishes.")
    }

    func requestSyncSetup(source: String) {
        syncSetupSource = source
        syncSetupRequestID = UUID()
    }

    func consumeSyncSetupRequest() -> (id: UUID, source: String)? {
        guard let requestID = syncSetupRequestID else { return nil }
        let source = syncSetupSource ?? "unknown"
        syncSetupRequestID = nil
        syncSetupSource = nil
        return (requestID, source)
    }

    private func refreshActiveKeyboardRequestIfNeeded(_ request: DictationRequest) -> Bool {
        guard activeRequest?.id == request.id else { return false }

        transitionKeyboardSession(.handoffStarted(request.id))
        if isRecording {
            transitionKeyboardSession(.recordingStarted(request.id))
            saveKeyboardHandoff(
                requestID: request.id,
                phase: .recordingStarted,
                message: "Listening"
            )
            saveKeyboardRuntimeStatus(
                isActive: true,
                activeRequestID: request.id,
                phase: .recording,
                message: "Listening",
                supportsBackgroundStart: canStartKeyboardRequestsInBackground
            )
            return true
        }

        if statusText == "Transcribing" || activeSession?.requestID == request.id {
            transitionKeyboardSession(.transcribing(request.id))
            try? store.saveStatus(.init(
                requestID: request.id,
                phase: .transcribing,
                message: "Transcribing"
            ))
            saveKeyboardHandoff(
                requestID: request.id,
                phase: .transcribingStarted,
                message: "Transcribing"
            )
            saveKeyboardRuntimeStatus(
                isActive: true,
                activeRequestID: request.id,
                phase: .transcribing,
                message: "Transcribing",
                supportsBackgroundStart: canStartKeyboardRequestsInBackground
            )
            return true
        }

        saveKeyboardHandoff(
            requestID: request.id,
            phase: .startAcknowledged,
            message: "Starting"
        )
        saveKeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: request.id,
            phase: .requested,
            message: "Starting",
            supportsBackgroundStart: canStartKeyboardRequestsInBackground
        )
        return true
    }

    private func recoverKeyboardRequestIfNeeded(_ request: DictationRequest) -> Bool {
        guard let status = try? store.status(),
              status.requestID == request.id,
              [.recording, .transcribing].contains(status.phase),
              activeRequest == nil,
              !isRecording
        else {
            return false
        }

        // Recovery must acquire the same durable ownership as a fresh start.
        // A stale URL must not resurrect A after the extension has claimed B.
        do { try store.claimRecovery(request) }
        catch {
            KeyboardDiagnosticsLog.record("recording.recoveryRejected", ["reason": "ownershipUnavailable"])
            return true
        }

        guard let session = try? store.recordingSession(requestID: request.id),
              let audioFileName = session.audioFileName,
              let audioURL = try? store.audioFileURL(fileName: audioFileName),
              FileManager.default.fileExists(atPath: audioURL.path)
        else {
            let message = "Recording was interrupted. Start a new voice note."
            try? store.clearPendingRequest(matching: request.id)
            KeyboardDiagnosticsLog.record("recording.recovery", ["outcome": "missingAudio"])
            try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: message))
            saveKeyboardHandoff(requestID: request.id, phase: .failed, message: message)
            statusText = message
            return true
        }

        guard prepareVoiceNoteLifecycleForPersistedRetry(sessionID: session.id) else {
            let message = "Finish the active voice note first"
            saveKeyboardHandoff(requestID: request.id, phase: .failed, message: message)
            return true
        }
        transitionKeyboardSession(.transcribing(request.id))
        activeRequest = request
        activeSession = session
        voiceNoteLifecycleRunner?.cancelAll()
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(
            sessionID: session.id,
            requestID: request.id
        )
        guard let lifecycleRunnerID = voiceNoteLifecycleRunner?.id,
              transitionVoiceNoteLifecycle(.retryRequested(session.id)),
              transitionVoiceNoteLifecycle(.transcriptionStarted(session.id))
        else {
            finishVoiceNoteLifecycle(sessionID: session.id)
            activeRequest = nil
            activeSession = nil
            return true
        }
        statusText = "Transcribing"
        try? store.saveStatus(.init(requestID: request.id, phase: .transcribing, message: "Recovering transcription"))
        saveKeyboardHandoff(
            requestID: request.id,
            phase: .transcribingStarted,
            message: "Recovering transcription"
        )
        saveKeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: request.id,
            phase: .transcribing,
            message: "Recovering transcription",
            supportsBackgroundStart: canStartKeyboardRequestsInBackground
        )
        recoverKeyboardTranscription(
            request: request,
            session: session,
            audioURL: audioURL,
            lifecycleRunnerID: lifecycleRunnerID
        )
        return true
    }

    #if DEBUG
    private func handleDebugURL(_ url: URL) -> Bool {
        guard url.scheme == MuesliAppConstants.urlScheme,
              url.host == MuesliAppConstants.debugHost,
              url.path == MuesliAppConstants.resetOnboardingPath
        else { return false }

        resetOnboardingForTesting()
        return true
    }

    func resetOnboardingForTesting() {
        OnboardingPreferenceKeys.clear()
        hasCompletedOnboarding = false
        onboardingTestTranscript = ""
        onboardingTestError = nil
        isOnboardingTestRecording = false
        isOnboardingTestTranscribing = false
        UserDefaults.standard.set(false, forKey: Self.onboardingCompletedKey)
        AppTelemetry.signal("debug_onboarding_reset")
    }

    private static func shouldResetOnboardingFromLaunchArguments() -> Bool {
        ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.resetOnboardingLaunchArgument)
    }

    private static func shouldConfigureForUITestingFromLaunchArguments() -> Bool {
        ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.uiTestingLaunchArgument)
    }

    private static func shouldSkipModelPrewarmForTesting() -> Bool {
        shouldConfigureForUITestingFromLaunchArguments()
            || (Bundle.main.bundleIdentifier == "com.samuelreed.muesli.ios.dev"
                && ProcessInfo.processInfo.arguments.contains("--muesli-validate-models"))
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private func configureForUITesting() {
        OnboardingPreferenceKeys.clear()
        hasCompletedOnboarding = true
        userName = "UI Tests"
        selectedUseCase = .everything
        selectedTranscriptionModel = .defaultModel
        transitionKeyboardSession(.stop(.off))
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        UserDefaults.standard.set(userName, forKey: Self.userNameKey)
        UserDefaults.standard.set(selectedUseCase.rawValue, forKey: Self.useCaseKey)
        UserDefaults.standard.set(AppSection.defaultPinnedStorage, forKey: MuesliPreferences.pinnedSectionsKey)
        UserDefaults.standard.set(true, forKey: MuesliPreferences.longVoiceNoteModeEnabledKey)
        UserDefaults.standard.set(60, forKey: MuesliPreferences.longVoiceNoteThresholdSecondsKey)
        // UI tests use a ready engine fixture, not multi-hundred-MB model files.
        // Keep its inventory consistent across Settings and foreground refreshes.
        uiTestDownloadedModels = [selectedTranscriptionModel]
        refreshDownloadedModels()
        modelPreparation = ModelPreparationState(
            phase: .ready,
            progress: 1,
            status: "\(selectedTranscriptionModel.shortName) ready",
            detail: "UI testing"
        )

        if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-model-progress") {
            hasCompletedOnboarding = false
            uiTestDownloadedModels = []
            refreshDownloadedModels()
            modelPreparation = ModelPreparationState()
        } else if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-search-audio") {
            let request = UUID()
            let session = RecordingSession(requestID: request, kind: .quickDictation, title: "Field recording",
                                           phase: .completed, audioFileName: "fixture.wav", keepsAudioRecording: true,
                                           scratchpadText: "scratchpad keyword")
            guard let url = try? store.audioFileURL(fileName: "fixture.wav"),
                  let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600),
                  let file = try? AVAudioFile(forWriting: url, settings: format.settings) else { return }
            audio.frameLength = 1600
            try? file.write(from: audio)
            recordingSessions = [session]
            if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-search-during-recording") {
                isRecording = true
            } else if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-search-during-meeting") {
                configureLiveMeetingTranscriptUITestFixture()
                recordingSessions.append(session)
            }
            if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-session-only") {
                cacheTranscript(Transcript(sessionID: session.id, text: "Session-only transcript", engineIdentifier: "local"))
            } else {
                dictationHistory = [DictationResult(requestID: request, text: "Original words", engineIdentifier: "local")]
            }
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.processingMeetingSummaryUITestLaunchArgument) {
            configureProcessingMeetingSummaryUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.liveMeetingTranscriptUITestLaunchArgument) {
            configureLiveMeetingTranscriptUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.processingMeetingUITestLaunchArgument) {
            configureProcessingMeetingUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.interruptedMeetingRecoveryUITestLaunchArgument) {
            configureInterruptedMeetingRecoveryUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.missingActiveMeetingHistoryUITestLaunchArgument) {
            configureMissingActiveMeetingHistoryUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.activeQuickNoteUITestLaunchArgument) {
            configureActiveQuickNoteUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.emptyNotepadUITestLaunchArgument) {
            configureEmptyNotepadUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.completedLongVoiceNoteUITestLaunchArgument) {
            configureCompletedLongVoiceNoteUITestFixture()
        } else if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.longVoiceNoteUITestLaunchArgument) {
            configureLongVoiceNoteUITestFixture()
        }
    }

    private func configureProcessingMeetingSummaryUITestFixture() {
        let operationID = UUID()
        var session = RecordingSession(
            kind: .meeting,
            title: "Summary Selection Meeting",
            startedAt: Date.now.addingTimeInterval(-90),
            endedAt: .now,
            phase: .transcribing,
            source: "iphone"
        )
        session.meetingOperationID = operationID
        let partialTranscript = Transcript(
            sessionID: session.id,
            text: "Raw transcript should no longer be selected after processing.",
            engineIdentifier: "ui-test",
            diarizationState: .processing,
            summaryState: .processing
        )
        session.transcriptID = partialTranscript.id
        activeSession = session
        recordingSessions = [session]
        transcriptCache[session.id] = partialTranscript
        meetingLifecycleRunner = MeetingLifecycleRunner(id: operationID, sessionID: session.id)
        transitionMeetingLifecycle(.transcriptionStarted(session.id))
        meetingStatusText = "Transcribing"

        // XCTest advances this fixture after verifying the initial detail state.
        finishMeetingSummaryPreview = { [weak self] in
            guard let self else { return }
            self.finishMeetingSummaryPreview = nil
            let completedTranscript = Transcript(
                id: partialTranscript.id,
                sessionID: session.id,
                text: partialTranscript.text,
                engineIdentifier: "ui-test",
                summaryText: "The generated meeting summary is selected by default.",
                diarizationState: .completed,
                summaryState: .completed
            )
            self.transcriptCache[session.id] = completedTranscript
            var completedSession = session
            completedSession.phase = .completed
            completedSession.meetingOperationID = nil
            self.recordingSessions = [completedSession]
            self.finishMeetingLifecycle(sessionID: session.id)
            self.meetingStatusText = "Ready"
        }
    }

    private func configureLiveMeetingTranscriptUITestFixture() {
        let operationID = UUID()
        var session = RecordingSession(
            kind: .meeting,
            title: "Live Transcript Meeting",
            startedAt: Date.now.addingTimeInterval(-20),
            phase: .recording,
            source: "iphone"
        )
        session.meetingOperationID = operationID
        let transcript = Transcript(
            sessionID: session.id,
            text: "This transcript appeared while the meeting was still recording.",
            engineIdentifier: "ui-test"
        )
        session.transcriptID = transcript.id
        activeSession = session
        recordingSessions = [session]
        transcriptCache[session.id] = transcript
        meetingRecorder = StreamingMeetingRecorder()
        meetingLifecycleRunner = MeetingLifecycleRunner(id: operationID, sessionID: session.id)
        transitionMeetingLifecycle(.startRequested(session.id))
        transitionMeetingLifecycle(.recordingStarted(session.id))
        meetingStatusText = "Recording"
    }

    private func configureProcessingMeetingUITestFixture() {
        let session = RecordingSession(
            kind: .meeting,
            title: "Processing Meeting",
            startedAt: Date.now.addingTimeInterval(-90),
            endedAt: .now,
            phase: .transcribing,
            audioFileName: "processing-meeting.wav",
            source: "iphone"
        )
        activeSession = session
        recordingSessions = [session]
        meetingLifecycleRunner = MeetingLifecycleRunner(sessionID: session.id)
        transitionMeetingLifecycle(.transcriptionStarted(session.id))
        meetingStatusText = "Transcribing"
    }

    private func configureInterruptedMeetingRecoveryUITestFixture() {
        let session = RecordingSession(
            kind: .meeting,
            title: "Interrupted Meeting",
            startedAt: Date.now.addingTimeInterval(-45),
            phase: .recording,
            audioFileName: "interrupted-meeting.wav",
            source: "iphone"
        )
        recordingSessions = [session]
        meetingStatusText = "Ready"
    }

    private func configureMissingActiveMeetingHistoryUITestFixture() {
        let session = RecordingSession(
            kind: .meeting,
            title: "Recovered Live Meeting",
            startedAt: Date.now.addingTimeInterval(-20),
            phase: .recording,
            source: "iphone"
        )

        activeSession = session
        recordingSessions = []
        meetingStatusText = "Recording"
        meetingLifecycleRunner = MeetingLifecycleRunner(sessionID: session.id)
        transitionMeetingLifecycle(.startRequested(session.id))
        transitionMeetingLifecycle(.recordingStarted(session.id))
        reconcileMeetingRuntime(with: [], reason: "ui_missing_durable_session")
    }

    private func configureLongVoiceNoteUITestFixture() {
        let request = DictationRequest()
        let session = RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: Date.now.addingTimeInterval(-61),
            phase: .recording,
            source: "app",
            isLongForm: true,
            longFormActivatedAt: .now,
            longFormThresholdSeconds: 60,
            protectedAudioUntilTranscriptCompletes: true
        )

        activeRequest = request
        activeSession = session
        recordingSessions = [session]
        isRecording = true
        recordingElapsedTime = 61
        longVoiceNoteCheckpointCount = 2
        longVoiceNoteAudioIsSecured = true
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(
            sessionID: session.id,
            requestID: request.id
        )
        voiceNoteLifecycleState = VoiceNoteLifecycleReducer.reduce(
            voiceNoteLifecycleState,
            event: .recordingStarted(session.id)
        )
        voiceNoteLifecycleState = VoiceNoteLifecycleReducer.reduce(
            voiceNoteLifecycleState,
            event: .longFormActivated(session.id)
        )
        presentedLongVoiceNoteSessionID = session.id
        statusText = "Audio saved locally"
    }

    private func configureActiveQuickNoteUITestFixture() {
        let request = DictationRequest()
        let session = RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: Date.now.addingTimeInterval(-18),
            phase: .recording,
            source: "app",
            longFormThresholdSeconds: 60
        )

        activeRequest = request
        activeSession = session
        recordingSessions = [session]
        isRecording = true
        recordingElapsedTime = 18
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(
            sessionID: session.id,
            requestID: request.id
        )
        voiceNoteLifecycleState = VoiceNoteLifecycleReducer.reduce(
            voiceNoteLifecycleState,
            event: .recordingStarted(session.id)
        )
        statusText = "Recording"
    }

    private func configureEmptyNotepadUITestFixture() {
        let request = DictationRequest()
        let session = RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: Date.now.addingTimeInterval(-1),
            phase: .completed,
            source: "app",
            isLongForm: true,
            longFormActivatedAt: .now,
            longFormThresholdSeconds: VoiceNoteRecordingSchedule.checkpointIntervalSeconds,
            scratchpadText: ""
        )
        recordingSessions = [session]
        presentedLongVoiceNoteSessionID = session.id
        statusText = "Ready"
    }

    private func configureActiveNotepadUITestFixture() {
        let request = DictationRequest()
        let session = RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: Date.now.addingTimeInterval(-1),
            phase: .recording,
            keepsAudioRecording: false,
            source: "app",
            isLongForm: true,
            longFormActivatedAt: .now,
            longFormThresholdSeconds: VoiceNoteRecordingSchedule.checkpointIntervalSeconds,
            protectedAudioUntilTranscriptCompletes: true,
            scratchpadText: ""
        )

        activeRequest = request
        activeSession = session
        recordingSessions = [session]
        isRecording = true
        recordingElapsedTime = 1
        longVoiceNoteCheckpointCount = 1
        longVoiceNoteAudioIsSecured = false
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(
            sessionID: session.id,
            requestID: request.id
        )
        voiceNoteLifecycleState = VoiceNoteLifecycleReducer.reduce(
            voiceNoteLifecycleState,
            event: .recordingStarted(session.id)
        )
        voiceNoteLifecycleState = VoiceNoteLifecycleReducer.reduce(
            voiceNoteLifecycleState,
            event: .longFormActivated(session.id)
        )
        presentedLongVoiceNoteSessionID = session.id
        statusText = "Recording"
    }

    private func configureCompletedLongVoiceNoteUITestFixture() {
        let request = DictationRequest()
        let session = RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: Date.now.addingTimeInterval(-62),
            endedAt: .now,
            phase: .completed,
            source: "app",
            isLongForm: true,
            longFormActivatedAt: Date.now.addingTimeInterval(-32),
            longFormThresholdSeconds: 30
        )
        let transcript = Transcript(
            sessionID: session.id,
            text: "Completed long voice note transcript.",
            engineIdentifier: selectedTranscriptionModel.engineIdentifier
        )

        recordingSessions = [session]
        cacheTranscript(transcript)
        presentedLongVoiceNoteSessionID = session.id
        statusText = "Ready"
    }
    #endif

    private func handleSyncBridgeURL(_ url: URL) -> Bool {
        guard url.scheme == MuesliAppConstants.urlScheme,
              url.host == MuesliAppConstants.syncHost
        else { return false }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let source = components?.queryItems?.first(where: { $0.name == MuesliAppConstants.sourceQueryItem })?.value
            ?? "deeplink"

        if MuesliPreferences.iCloudSyncEnabled {
            syncSetupSource = source
            iCloudSyncStatusText = "Already syncing with your Mac through private iCloud."
            AppTelemetry.signal("bridge_enable_completed", parameters: ["platform": "ios", "source": source, "already_enabled": "true"])
            syncICloudTextIfEnabled(reason: "bridge_qr_existing")
            return true
        }

        syncSetupSource = source
        syncSetupRequestID = UUID()
        iCloudSyncStatusText = "Continue setup with private iCloud sync."
        AppTelemetry.signal("ios_bridge_deeplink_opened", parameters: ["source": source])
        return true
    }

    private func handleSettingsURL(_ url: URL) -> Bool {
        guard url.scheme == MuesliAppConstants.urlScheme,
              url.host == MuesliAppConstants.settingsHost
        else { return false }

        settingsNavigationRequestID = UUID()
        return true
    }

    func toggleRecording() {
        if isRecording {
            MuesliHaptics.dictationStop()
            if let session = activeSession,
               pipelinedNotepadSessionIDs.contains(session.id) {
                stopPipelinedNotepadRecording()
            } else {
                stopRecording()
            }
        } else if statusText != "Transcribing" {
            MuesliHaptics.dictationStart()
            startRecording(for: DictationRequest(), source: "app")
        }
    }

    var isPipelinedNotepadCaptureEnabled: Bool {
        MuesliPreferences.keyboardSessionModeEnabled
    }

    func canStartNotepadBurst(sessionID: UUID) -> Bool {
        isPipelinedNotepadCaptureEnabled
            && !isRecording
            && !hasMeetingRecordingInProgress
            && !isRemovingTranscriptionModel
            && isTranscriptionModelReady
            && (presentedLongVoiceNoteSessionID == sessionID || pipelinedNotepadSessionIDs.contains(sessionID))
    }

    func usesPipelinedNotepadCapture(sessionID: UUID) -> Bool {
        pipelinedNotepadSessionIDs.contains(sessionID)
    }

    func consumeNotepadBurstCompletions(sessionID: UUID) -> [NotepadBurstCompletion] {
        let matching = notepadBurstCompletions.filter { $0.sessionID == sessionID }
        guard !matching.isEmpty else { return [] }
        let matchingIDs = Set(matching.map(\.id))
        notepadBurstCompletions.removeAll { matchingIDs.contains($0.id) }
        return matching
    }

    func startNotepadRecording(seedText: String = "", sessionID: UUID? = nil) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(MuesliAppConstants.directStartNotepadUITestLaunchArgument) {
            configureActiveNotepadUITestFixture()
            return
        }
        #endif
        if isPipelinedNotepadCaptureEnabled {
            startPipelinedNotepadRecording(seedText: seedText, sessionID: sessionID)
            return
        }
        guard !isRecording, statusText != "Transcribing" else { return }
        MuesliHaptics.dictationStart()
        startRecording(
            for: DictationRequest(),
            source: "app",
            startsAsNotepad: true,
            initialScratchpadText: seedText
        )
    }

    static func makePipelinedNotepadSession(
        request: DictationRequest,
        seedText: String,
        captureStartedAt: Date
    ) -> RecordingSession {
        RecordingSession(
            requestID: request.id,
            kind: .quickDictation,
            startedAt: captureStartedAt,
            keepsAudioRecording: false,
            source: "app",
            longFormThresholdSeconds: VoiceNoteRecordingSchedule.checkpointIntervalSeconds,
            scratchpadText: seedText
        )
    }

    private func startPipelinedNotepadRecording(seedText: String, sessionID: UUID?) {
        guard isTranscriptionModelReady else {
            ensureModelReadyForRecording()
            return
        }
        guard selectedTranscriptionModel.isDownloaded else {
            statusText = "\(selectedTranscriptionModel.shortName) is still downloading"
            if !isSelectedModelDownloadSuppressed {
                prepareSelectedModel(reason: "notepad_recording")
            }
            return
        }
        guard !isRecording,
              activeRequest == nil,
              !hasMeetingRecordingInProgress,
              !voiceNoteLifecycleState.isWorkActive,
              !isRemovingTranscriptionModel
        else { return }

        let existingSession = sessionID.flatMap { try? store.activeRecordingSession(id: $0) }
        if sessionID != nil, existingSession?.startedAsNotepad != true {
            statusText = "Notepad is unavailable"
            return
        }

        let request = DictationRequest(
            id: existingSession?.requestID ?? UUID(),
            createdAt: existingSession?.createdAt ?? .now
        )
        let captureStartedAt = Date.now
        var session = existingSession ?? Self.makePipelinedNotepadSession(
            request: request,
            seedText: seedText,
            captureStartedAt: captureStartedAt
        )
        let priorPhase = session.phase
        let priorAudioFileName = session.audioFileName

        activeRequest = request
        activeSession = session
        pipelinedNotepadSessionIDs.insert(session.id)
        cancelledNotepadTranscriptionSessionIDs.remove(session.id)
        setUsesPersistentKeyboardSession(true, for: request.id)
        statusText = "Starting"

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let audioURL = try self.store.newDictationAudioFileURL(startedAt: captureStartedAt)
                session.phase = .recording
                session.audioFileName = audioURL.lastPathComponent
                session.scratchpadText = seedText
                session.errorMessage = nil
                session.endedAt = nil
                session.protectedAudioUntilTranscriptCompletes = false
                session.hasDurableAudioCheckpoint = false
                try self.store.saveSession(session)

                if !self.isKeyboardSessionArmed {
                    await self.startKeyboardSessionMode()
                }
                guard MuesliPreferences.keyboardSessionModeEnabled,
                      await self.ensureKeyboardSessionKeeperRunning(publishReady: false),
                      self.keyboardSessionKeeper.canAcceptStartCommand
                else {
                    throw AudioRecorder.RecordingError.startFailed(stage: "Notepad microphone standby")
                }
                guard self.activeRequest?.id == request.id,
                      self.activeSession?.id == session.id
                else { return }

                try self.keyboardSessionKeeper.beginSegment(outputURL: audioURL)
                self.activeSession = session
                self.isRecording = true
                guard self.beginVoiceNoteLifecycle(
                    sessionID: session.id,
                    requestID: request.id,
                    threshold: nil
                ), let promoted = self.promoteActiveVoiceNoteToLongForm(sessionID: session.id)
                else {
                    throw VoiceNoteCaptureFailure.invalidLifecycleTransition
                }
                session = promoted
                self.activeSession = promoted
                if let index = self.recordingSessions.firstIndex(where: { $0.id == session.id }) {
                    self.recordingSessions[index] = promoted
                } else {
                    self.recordingSessions.insert(promoted, at: 0)
                }
                self.startRecordingTimer(startedAt: captureStartedAt)
                self.startMetering { [weak self] level in
                    self?.inputLevel = level
                }
                self.statusText = "Recording"
                try? self.store.saveStatus(.init(requestID: request.id, phase: .recording))
                AppTelemetry.signal("notepad_pipelined_burst_started", parameters: [
                    "warm_session": "true",
                ])
            } catch {
                self.keyboardSessionKeeper.cancelSegment()
                session.phase = existingSession == nil ? .failed : priorPhase
                session.audioFileName = priorAudioFileName
                session.errorMessage = error.localizedDescription
                try? self.store.saveSession(session)
                if let index = self.recordingSessions.firstIndex(where: { $0.id == session.id }) {
                    self.recordingSessions[index] = session
                }
                self.activeRequest = nil
                self.activeSession = nil
                self.clearPersistentKeyboardSessionRoute(for: request.id)
                self.isRecording = false
                self.stopMetering()
                self.stopRecordingTimer()
                self.finishVoiceNoteLifecycle(sessionID: session.id)
                self.statusText = error.localizedDescription
                AppTelemetry.failure(
                    "notepad_pipelined_burst_failed",
                    domain: .audio,
                    stage: "start",
                    error: error
                )
            }
        }
    }

    private func stopPipelinedNotepadRecording() {
        guard isRecording,
              let request = activeRequest,
              var session = activeSession,
              session.startedAsNotepad,
              pipelinedNotepadSessionIDs.contains(session.id)
        else { return }

        guard transitionVoiceNoteLifecycle(.stopRequested(session.id)) else { return }
        stopVoiceNoteRecordingTasks(sessionID: session.id)
        isRecording = false
        stopMetering()
        stopRecordingTimer()

        do {
            let segment = try keyboardSessionKeeper.finishSegment()
            session.phase = .transcriptionQueued
            session.endedAt = .now
            session.audioFileName = segment.audioURL.lastPathComponent
            session.errorMessage = nil
            session.protectedAudioUntilTranscriptCompletes = false
            session.hasDurableAudioCheckpoint = false
            try store.saveSession(session)
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            }

            activeRequest = nil
            activeSession = nil
            clearPersistentKeyboardSessionRoute(for: request.id)
            finishVoiceNoteLifecycle(sessionID: session.id)
            statusText = "Ready"
            try? store.saveStatus(.idle)
            publishKeyboardSessionReadyIfAvailable()
            enqueuePipelinedNotepadTranscription(
                PendingNotepadTranscription(
                    id: UUID(),
                    sessionID: session.id,
                    model: selectedTranscriptionModel,
                    audioURL: segment.audioURL
                )
            )
            AppTelemetry.signal("notepad_pipelined_burst_stopped")
        } catch {
            keyboardSessionKeeper.cancelSegment()
            session.phase = .failed
            session.errorMessage = error.localizedDescription
            try? store.saveSession(session)
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            }
            activeRequest = nil
            activeSession = nil
            clearPersistentKeyboardSessionRoute(for: request.id)
            finishVoiceNoteLifecycle(sessionID: session.id)
            statusText = error.localizedDescription
            AppTelemetry.failure(
                "notepad_pipelined_burst_failed",
                domain: .audio,
                stage: "stop",
                error: error
            )
        }
    }

    private func enqueuePipelinedNotepadTranscription(_ job: PendingNotepadTranscription) {
        let previous = notepadTranscriptionTail
        pendingNotepadTranscriptions[job.id] = job
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.transcribePipelinedNotepadBurst(job)
            self.finishPipelinedNotepadTranscription(jobID: job.id)
        }
        notepadTranscriptionTasks[job.id] = task
        notepadTranscriptionTail = task
        notepadTranscriptionTailID = job.id
    }

    private func transcribePipelinedNotepadBurst(_ job: PendingNotepadTranscription) async {
        guard !cancelledNotepadTranscriptionSessionIDs.contains(job.sessionID) else { return }
        let backgroundTaskID = beginTranscriptionBackgroundTask()
        defer { endTranscriptionBackgroundTask(matching: backgroundTaskID) }
        updatePipelinedNotepadPhase(sessionID: job.sessionID, phase: .transcribing)

        do {
            await engine.selectModel(job.model)
            let outcome = try await runOfflineTranscriptionJob(
                audioURL: job.audioURL,
                onTimeout: {}
            ) { [engine] progress in
                try await engine.transcribe(audioURL: job.audioURL, progress: progress)
            }
            guard case .completed(let rawText) = outcome,
                  !Task.isCancelled,
                  !cancelledNotepadTranscriptionSessionIDs.contains(job.sessionID)
            else { return }

            let segmentText = postProcessTranscript(rawText)
            let storedSession: RecordingSession?
            if activeSession?.id == job.sessionID {
                storedSession = activeSession
            } else {
                storedSession = try store.activeRecordingSession(id: job.sessionID)
            }
            guard var session = storedSession else { return }

            let documentText = NotepadDocumentComposer.appending(
                segment: segmentText,
                to: session.scratchpadText ?? ""
            )
            let existingTranscript = try? store.transcript(for: session.id)
            let transcript = Transcript(
                id: existingTranscript?.id ?? UUID(),
                sessionID: session.id,
                text: documentText,
                createdAt: existingTranscript?.createdAt ?? .now,
                engineIdentifier: engine.identifier
            )
            try store.saveTranscript(transcript)
            cacheTranscript(transcript)

            session.scratchpadText = documentText
            session.transcriptID = transcript.id
            session.engineIdentifier = engine.identifier
            session.errorMessage = nil
            session.lastTranscriptionAttemptAt = .now
            session.lastTranscriptionFailureReason = nil
            session.protectedAudioUntilTranscriptCompletes = false
            session.hasDurableAudioCheckpoint = false
            if session.audioFileName == job.audioURL.lastPathComponent,
               activeSession?.id != session.id {
                session.audioFileName = nil
            }
            session.phase = pipelinedNotepadCompletionPhase(
                sessionID: session.id,
                completingJobID: job.id
            )
            try store.deleteAudioFile(fileName: job.audioURL.lastPathComponent)
            try store.saveSession(session)
            if activeSession?.id == session.id {
                activeSession = session
            }
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            } else {
                recordingSessions.insert(session, at: 0)
            }
            upsertNotepadResult(for: session, text: documentText)
            notepadBurstCompletions.append(
                NotepadBurstCompletion(id: job.id, sessionID: session.id, text: segmentText)
            )
            AppTelemetry.signal("notepad_pipelined_transcription_completed", parameters: [
                "empty": segmentText.isEmpty ? "true" : "false",
            ])
        } catch {
            guard !Task.isCancelled,
                  !cancelledNotepadTranscriptionSessionIDs.contains(job.sessionID)
            else { return }
            try? store.deleteAudioFile(fileName: job.audioURL.lastPathComponent)
            if var session = try? store.activeRecordingSession(id: job.sessionID) {
                session.errorMessage = error.localizedDescription
                session.lastTranscriptionFailureReason = voiceNoteFailureReason(for: error)
                session.phase = pipelinedNotepadCompletionPhase(
                    sessionID: session.id,
                    completingJobID: job.id,
                    failure: true
                )
                if session.audioFileName == job.audioURL.lastPathComponent {
                    session.audioFileName = nil
                }
                try? store.saveSession(session)
                if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                    recordingSessions[index] = session
                }
            }
            AppTelemetry.failure(
                "notepad_pipelined_transcription_failed",
                domain: .transcription,
                stage: "offline_transcription",
                error: error
            )
        }
    }

    private func pipelinedNotepadCompletionPhase(
        sessionID: UUID,
        completingJobID: UUID,
        failure: Bool = false
    ) -> RecordingSessionPhase {
        if isRecording, activeSession?.id == sessionID {
            return .recording
        }
        let remaining = pendingNotepadTranscriptions.values.filter {
            $0.sessionID == sessionID && $0.id != completingJobID
        }.count
        if remaining > 0 {
            return .transcribing
        }
        return failure ? .failed : .completed
    }

    private func updatePipelinedNotepadPhase(
        sessionID: UUID,
        phase: RecordingSessionPhase
    ) {
        guard !(isRecording && activeSession?.id == sessionID),
              var session = try? store.activeRecordingSession(id: sessionID)
        else { return }
        session.phase = phase
        session.lastTranscriptionAttemptAt = .now
        try? store.saveSession(session)
        if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
            recordingSessions[index] = session
        }
    }

    private func finishPipelinedNotepadTranscription(jobID: UUID) {
        notepadTranscriptionTasks.removeValue(forKey: jobID)
        pendingNotepadTranscriptions.removeValue(forKey: jobID)
        if notepadTranscriptionTailID == jobID {
            notepadTranscriptionTail = nil
            notepadTranscriptionTailID = nil
        }
    }

    private func cancelPipelinedNotepadTranscriptions(sessionID: UUID) {
        cancelledNotepadTranscriptionSessionIDs.insert(sessionID)
        let matchingJobs = pendingNotepadTranscriptions.values.filter { $0.sessionID == sessionID }
        for job in matchingJobs {
            notepadTranscriptionTasks[job.id]?.cancel()
            try? store.deleteAudioFile(fileName: job.audioURL.lastPathComponent)
            notepadTranscriptionTasks.removeValue(forKey: job.id)
            pendingNotepadTranscriptions.removeValue(forKey: job.id)
        }
        if let tailID = notepadTranscriptionTailID,
           matchingJobs.contains(where: { $0.id == tailID }) {
            notepadTranscriptionTail = nil
            notepadTranscriptionTailID = nil
        }
        notepadBurstCompletions.removeAll { $0.sessionID == sessionID }
        pipelinedNotepadSessionIDs.remove(sessionID)
    }

    var canStopVoiceNoteTranscription: Bool {
        guard !isRecording, let runner = voiceNoteLifecycleRunner else { return false }
        switch voiceNoteLifecycleState.phase {
        case .transcribing(let id), .transcriptionQueued(let id):
            return runner.sessionID == id
        default:
            return false
        }
    }

    func stopVoiceNoteTranscription() {
        guard canStopVoiceNoteTranscription,
              let runner = voiceNoteLifecycleRunner,
              var session = activeSession ?? (try? store.activeRecordingSession(id: runner.sessionID)),
              session.id == runner.sessionID
        else { return }

        let hasAudio = session.audioFileName.flatMap { try? store.audioFileURL(fileName: $0) }
            .map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let message = hasAudio
            ? "Transcription stopped. Your recording is saved; retry it from Recent Voice Notes."
            : "Transcription stopped. No saved audio is available."
        session.phase = .failed
        session.errorMessage = message
        session.lastTranscriptionFailureReason = .interrupted
        session.protectedAudioUntilTranscriptCompletes = hasAudio
        do {
            try store.saveSession(session)
        } catch {
            statusText = "Could not save the recording: \(error.localizedDescription)"
            return
        }

        // Invalidate ownership before cancelling. Late progress/results must not
        // overwrite this saved note or a new recording, even if Core ML takes
        // time to return from an in-flight operation.
        finishVoiceNoteLifecycle(sessionID: session.id)
        endTranscriptionBackgroundTask()
        activeSession = nil
        activeRequest = nil
        try? store.clearPendingRequest(matching: runner.requestID)
        try? store.clearPendingCommand(matching: runner.requestID)
        try? store.saveStatus(.init(requestID: runner.requestID, phase: .failed, message: message))
        saveKeyboardHandoff(requestID: runner.requestID, phase: .failed, message: message)
        transitionKeyboardSession(.requestFinished)
        clearPersistentKeyboardSessionRoute(for: runner.requestID)
        saveKeyboardRuntimeStatus(isActive: false, activeRequestID: nil, phase: .failed, message: message)
        liveDictationTranscript = ""
        realtimeDictationCommittedText = ""
        clearKeyboardLiveTranscript()
        statusText = message
        requestHistoryRefresh()
        Task { [liveActivityController] in
            await liveActivityController.end(
                phase: "Stopped", detail: "Transcription stopped",
                session: session, dismissal: .immediate
            )
        }
    }

    func cancelActiveRecording() {
        guard let request = activeRequest else { return }
        let source = isKeyboardHandoffActive ? "keyboard" : "app"
        MuesliHaptics.dictationStop()
        cancelRecording(requestID: request.id, source: .appUser)
        AppTelemetry.signal("dictation_cancelled", parameters: ["source": source])
    }

    /// Cancels only the active spoken passage in a Notepad. The accumulated
    /// document remains available, and a temporary segment created for a
    /// resumed burst is removed once recording has stopped.
    func discardCurrentNotepadBurst(
        sessionID: UUID,
        restoring restoreSessionID: UUID?,
        documentText: String
    ) {
        guard let activeSession,
              activeSession.id == sessionID,
              activeSession.startedAsNotepad
        else { return }

        let restoredSessionID = restoreSessionID ?? sessionID
        cancelActiveRecording()
        if restoredSessionID == sessionID {
            preserveNotepadDocumentAfterDiscardingBurst(
                sessionID: sessionID,
                text: documentText
            )
        } else {
            saveNotepadDocument(sessionID: restoredSessionID, text: documentText)
        }
        presentedLongVoiceNoteSessionID = restoredSessionID

        guard restoredSessionID != sessionID else {
            AppTelemetry.signal("notepad_burst_discarded", parameters: [
                "restored_previous_segment": "false",
            ])
            return
        }

        Task { @MainActor [weak self] in
            guard let self,
                  let discardedSession = try? self.store.activeRecordingSession(id: sessionID)
            else { return }

            do {
                try await self.discardVoiceNoteSession(discardedSession)
                self.scheduleICloudSyncAfterLocalChange(reason: "notepad_burst_discarded")
                AppTelemetry.signal("notepad_burst_discarded", parameters: [
                    "restored_previous_segment": "true",
                ])
            } catch {
                AppTelemetry.failure(
                    "notepad_burst_discard_failed",
                    domain: .persistence,
                    stage: "discard_current_segment",
                    error: error,
                    parameters: ["session_id": sessionID.uuidString]
                )
            }
        }
    }

    /// Keeps user-authored text from the first Notepad segment after its
    /// recording is discarded. The spoken passage remains cancelled and its
    /// audio is not retained, but the session becomes a completed text-only
    /// document so it can be reopened from history.
    func preserveNotepadDocumentAfterDiscardingBurst(sessionID: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            updateVoiceNoteScratchpad(sessionID: sessionID, text: text)
            return
        }

        do {
            guard var session = try store.activeRecordingSession(id: sessionID),
                  session.startedAsNotepad,
                  session.phase == .cancelled
            else { return }

            session.phase = .completed
            session.endedAt = session.endedAt ?? .now
            session.scratchpadText = text
            session.audioFileName = nil
            session.keepsAudioRecording = false
            session.hasDurableAudioCheckpoint = false
            session.protectedAudioUntilTranscriptCompletes = false
            session.errorMessage = nil
            try store.saveSession(session)

            if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
                recordingSessions[index] = session
            }
            upsertNotepadResult(for: session, text: text)
        } catch {
            clipboardStatusText = "Notepad save failed"
            clearClipboardStatusSoon()
            AppTelemetry.failure(
                "notepad_document_save_failed",
                domain: .persistence,
                stage: "preserve_after_burst_discard",
                error: error,
                parameters: ["session_id": sessionID.uuidString]
            )
        }
    }

    /// Reads the whole history now and publishes it, superseding any in-flight deferred read.
    func refreshHistory() {
        #if DEBUG
        guard !Self.shouldConfigureForUITestingFromLaunchArguments() else { return }
        #endif
        historySnapshotGeneration &+= 1
        historyRefreshTask?.cancel()
        historyRefreshTask = nil
        do {
            applyHistorySnapshot(try historySnapshotLoader())
        } catch {
            statusText = error.localizedDescription
        }
    }

    /// Coalesces save-triggered refreshes into one detached read off the main actor.
    func requestHistoryRefresh() {
        #if DEBUG
        guard !Self.shouldConfigureForUITestingFromLaunchArguments() else { return }
        #endif
        historyRefreshRequests += 1
        guard historyRefreshTask == nil else { return }
        let load = historySnapshotLoader
        historyRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let requestedAt = self.historyRefreshRequests
            let generation = self.historySnapshotGeneration
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SharedStoreHistorySnapshot, Error> in
                do { return .success(try load()) } catch { return .failure(error) }
            }.value
            guard !Task.isCancelled else { return }
            self.historyRefreshTask = nil
            let hasNewerRequest = self.historyRefreshRequests != requestedAt
            // Apply only if no sync refresh, meeting lifecycle transition, or newer save request superseded this read.
            if self.historySnapshotGeneration == generation, !hasNewerRequest {
                switch result {
                case .success(let snapshot):
                    self.applyHistorySnapshot(snapshot)
                case .failure(let error):
                    self.statusText = error.localizedDescription
                }
            }
            if hasNewerRequest {
                self.requestHistoryRefresh()
            }
        }
    }

    private func applyHistorySnapshot(_ snapshot: SharedStoreHistorySnapshot) {
        let persistedSessions = snapshot.sessions
        let inventoryActiveSession = activeSession?.kind == .meeting ? nil : activeSession
        let repairedSessions = RecordingSessionInventory.preservingActiveSession(
            inventoryActiveSession,
            in: persistedSessions
        )
        if let inventoryActiveSession,
           !persistedSessions.contains(where: { $0.id == inventoryActiveSession.id }) {
            AppTelemetry.failure(
                "recording_session_inventory_repaired",
                domain: .stateMachine,
                stage: "history_refresh",
                reason: "active_session_missing",
                parameters: [
                    "kind": inventoryActiveSession.kind.rawValue,
                    "phase": inventoryActiveSession.phase.rawValue,
                ]
            )
        }
        historyPresentationPublicationIsSuspended = true
        defer {
            historyPresentationPublicationIsSuspended = false
            publishVoiceNoteHistoryPresentationIfNeeded()
        }
        reconcileMeetingRuntime(with: persistedSessions, reason: "history_refresh")
        // Publishing an equal value still invalidates every list that reads it, so only publish news.
        if deletedResultSessionIDs != snapshot.deletedResultSessionIDs {
            deletedResultSessionIDs = snapshot.deletedResultSessionIDs
        }
        if dictationHistory != snapshot.history {
            dictationHistory = snapshot.history
        }
        if recordingSessions != repairedSessions {
            recordingSessions = repairedSessions
        }
        let transcripts = transcriptsBySessionID(snapshot.transcripts)
        if transcriptCache != transcripts {
            transcriptCache = transcripts
        }
        if let newest = snapshot.history.first?.text, newest != lastTranscript {
            lastTranscript = newest
        }
    }

    private func publishVoiceNoteHistoryPresentationIfNeeded() {
        guard !historyPresentationPublicationIsSuspended,
              !voiceNoteHistoryPresentation.matches(
                history: dictationHistory,
                sessions: recordingSessions
              )
        else { return }

        voiceNoteHistoryPresentation = voiceNoteHistoryPresentation.updated(
            history: dictationHistory,
            sessions: recordingSessions
        )
    }

    func reconcileMeetingRuntime(reason: String) {
        do {
            let persistedSessions = try store.recordingSessions()
            reconcileMeetingRuntime(with: persistedSessions, reason: reason)
        } catch {
            AppTelemetry.failure(
                "meeting_runtime_reconciliation_failed",
                domain: .stateMachine,
                stage: reason,
                error: error,
                reason: "inventory_unavailable"
            )
        }
    }

    private func reconcileMeetingRuntime(
        with persistedSessions: [RecordingSession],
        reason: String
    ) {
        let snapshot = MeetingRuntimeSnapshot(
            lifecycle: meetingLifecycleState,
            activeSessionID: activeSession?.kind == .meeting ? activeSession?.id : nil,
            persistedSessionIDs: Set(
                persistedSessions.lazy.filter { $0.kind == .meeting }.map(\.id)
            ),
            recorderIsPresent: meetingRecorder != nil,
            persistedSessionPhases: Dictionary(uniqueKeysWithValues: persistedSessions.lazy
                .filter { $0.kind == .meeting }
                .map { ($0.id, $0.phase) })
        )
        let issues = MeetingRuntimeInvariant.issues(in: snapshot)
        if !issues.isEmpty {
            AppTelemetry.failure(
                "meeting_runtime_invariant_violated",
                domain: .stateMachine,
                stage: reason,
                reason: issues.map(\.telemetryName).joined(separator: ","),
                parameters: ["phase": meetingLifecycleState.phase.telemetryName]
            )
        }

        guard let sessionID = meetingLifecycleState.activeSessionID else {
            let hadOrphanedRuntime = activeSession?.kind == .meeting
                || meetingRecorder != nil
                || meetingVadController != nil
            if activeSession?.kind == .meeting {
                activeSession = nil
            }
            if hadOrphanedRuntime {
                stopOrphanedMeetingCapture()
            }
            for session in persistedSessions where session.kind == .meeting {
                switch session.phase {
                case .recording, .transcribing:
                    recoverPersistedMeeting(session, reason: "orphaned_\(session.phase.rawValue)")
                case .transcriptionQueued, .completed, .failed, .cancelled:
                    break
                }
            }
            return
        }

        guard let persistedSession = persistedSessions.first(where: {
            $0.id == sessionID && $0.kind == .meeting
        }) else {
            stopOrphanedMeetingCapture()
            activeSession = nil
            meetingStatusText = "Meeting was removed and stale work was stopped"
            finishMeetingLifecycle(sessionID: sessionID)
            return
        }

        guard persistedSession.phase.isCompatible(with: meetingLifecycleState.phase),
              persistedSession.meetingOperationID == meetingLifecycleRunner?.id
        else {
            stopOrphanedMeetingCapture()
            activeSession = nil
            meetingStatusText = persistedSession.phase == .completed
                ? "Ready"
                : (persistedSession.errorMessage ?? "Meeting work ended")
            finishMeetingLifecycle(sessionID: sessionID)
            return
        }

        activeSession = persistedSession

        if !meetingLifecycleState.allowsRecorder, meetingRecorder != nil {
            meetingVadController?.stop()
            meetingRecorder?.cancel()
            meetingRecorder = nil
            meetingVadController = nil
            stopMetering()
        }

        guard meetingLifecycleState.requiresRecorder else { return }
        guard let meetingRecorder else {
            recoverPersistedMeeting(persistedSession, reason: "missing_recorder")
            finishMeetingLifecycle(sessionID: sessionID)
            return
        }

        if reason == "foreground", !meetingRecorder.isCapturingAudio {
            do {
                _ = try meetingRecorder.resumeIfNeeded(routeStage: "meeting foreground recovery")
            } catch {
                recoverPersistedMeeting(persistedSession, reason: "foreground_resume_failed")
                finishMeetingLifecycle(sessionID: sessionID)
            }
        }
    }

    private func recoverPersistedMeeting(_ session: RecordingSession, reason: String) {
        let recovered: RecordingSession?
        do {
            recovered = try store.transitionMeetingSession(
                id: session.id,
                expectedPhases: [session.phase],
                expectedOperationID: session.meetingOperationID,
                update: { persisted in
                    persisted.endedAt = persisted.endedAt ?? .now
                    if persisted.audioFileName == nil {
                        persisted.phase = .failed
                        persisted.errorMessage = "Meeting audio was interrupted before it could be saved."
                    } else {
                        persisted.phase = .transcriptionQueued
                        persisted.errorMessage = "Meeting recording was interrupted. Audio is ready to transcribe."
                    }
                    persisted.meetingOperationID = nil
                }
            )
        } catch {
            recovered = nil
        }
        activeSession = nil
        stopOrphanedMeetingCapture()
        meetingStatusText = recovered?.errorMessage ?? "Meeting recording interrupted"
        if let recovered {
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = recovered
            } else {
                recordingSessions.insert(recovered, at: 0)
            }
        }
        AppTelemetry.signal("meeting_recovered_to_durable_state", parameters: ["reason": reason])
    }

    private func stopOrphanedMeetingCapture() {
        meetingVadController?.stop()
        meetingRecorder?.cancel()
        meetingRecorder = nil
        meetingVadController = nil
        stopMetering()
        cleanupMeetingChunks(cancelTasks: true)
        meetingStatusText = "Meeting recording recovered"
    }

    private func transcriptsBySessionID(_ transcripts: [Transcript]) -> [UUID: Transcript] {
        transcripts.reduce(into: [:]) { cache, transcript in
            cache[transcript.sessionID] = transcript
        }
    }

    private func cacheTranscript(_ transcript: Transcript) {
        transcriptCache[transcript.sessionID] = transcript
    }

    private func removeCachedTranscript(for sessionID: UUID) {
        transcriptCache.removeValue(forKey: sessionID)
    }

    private func postProcessTranscript(_ text: String) -> String {
        TranscriptPostProcessor(store: store).process(text)
    }

    /// Cleans a finished voice note with the cleanup model when the user turned
    /// it on. Keyboard dictation isn't cleaned. Any failure, rejection or
    /// timeout keeps `text` unchanged.
    private func cleanUpTranscript(_ text: String, fromKeyboard: Bool) async -> String {
        guard !fromKeyboard, TranscriptCleanupPreferences.isEnabled(), CleanupModelStore.shared.isReady else { return text }
        statusText = "Cleaning up"
        guard let cleaned = await TranscriptCleaner.clean(text, source: "voice_note") else { return text }
        // The model can respell names, so the user's dictionary has the last
        // word. `text` already had it applied, so unchanged text skips it.
        guard cleaned != text, MuesliPreferences.customDictionaryEnabled,
              let customWords = try? store.customWords(), !customWords.isEmpty else { return cleaned }
        return CustomWordMatcher.apply(text: cleaned, customWords: customWords)
    }

    func copyToClipboard(_ result: DictationResult) {
        UIPasteboard.general.string = result.text
        clipboardStatusText = "Copied"
        AppTelemetry.signal("dictation_copied")

        clearClipboardStatusSoon()
    }

    /// Whether this process still has work in flight for the given session.
    ///
    /// The persisted phase cannot answer this: a session can sit in .recording
    /// forever after a crash with nothing running, and those are exactly the
    /// rows worth deleting.
    ///
    /// `activeSession` alone cannot answer it either. It is cleared at a dozen
    /// points while transcription continues, so a voice note can be queued or
    /// mid-transcription with no active session reference. Deleting its
    /// artifacts then fails that work, or lets it save the session again and
    /// resurrect a note the UI reported as deleted. The voice-note lifecycle
    /// tracks that window, so it is the authority here.
    func isCapturingVoiceNote(sessionID: UUID) -> Bool {
        if activeSession?.id == sessionID { return true }
        if pendingNotepadTranscriptions.values.contains(where: { $0.sessionID == sessionID }) {
            return true
        }
        return voiceNoteLifecycleState.activeSessionID == sessionID
            && voiceNoteLifecycleState.isWorkActive
    }

    /// Removes a capture session and everything derived from it: its audio,
    /// transcript, cached transcript, and any long-form checkpoints. Shared by
    /// the completed and unrecoverable delete paths so a partial session is
    /// cleaned up as thoroughly as a finished one.
    ///
    /// Throws if the session row itself survives. That row is what the timeline
    /// is built from, so leaving it behind means the voice note reappears on
    /// the next history reload after the user was told it was deleted.
    /// Deletes a session and everything derived from it.
    ///
    /// There is no transaction spanning the filesystem and SQLite, so a later
    /// step can fail after an earlier one has already destroyed something. What
    /// is guaranteed instead is that the session row never describes data that
    /// no longer exists: after each irreversible step the row is rewritten to
    /// reflect what actually remains, before anything else is allowed to fail.
    ///
    /// A partial failure therefore leaves a session that is honest about itself
    /// -- an "Audio unavailable" row, which the timeline already models and the
    /// user can delete again -- rather than one still advertising a recording
    /// that has been erased.
    ///
    /// Order matters: audio goes first. Deleting a voice note is a privacy
    /// claim, so the recording is the one artifact that must not survive a
    /// half-completed delete.
    private func discardVoiceNoteSession(_ session: RecordingSession) async throws {
        var remaining = session

        // SharedStore.deleteAudioFile no-ops when the file is absent, so a
        // missing recording -- the usual case for a row that already reads
        // "Audio unavailable" -- is not an error here.
        if let audioFileName = remaining.audioFileName {
            try store.deleteAudioFile(fileName: audioFileName)
            remaining.audioFileName = nil
            remaining.hasDurableAudioCheckpoint = false
            remaining.protectedAudioUntilTranscriptCompletes = false
            try reconcile(remaining, afterDeleting: session)
        }

        try store.deleteTranscript(for: session.id)
        removeCachedTranscript(for: session.id)
        if remaining.transcriptID != nil {
            remaining.transcriptID = nil
            try reconcile(remaining, afterDeleting: session)
        }

        // Awaited rather than fired into a detached Task, so the caller cannot
        // report a completed deletion while checkpoint audio is still on disk.
        if session.longFormThresholdSeconds != nil {
            try await voiceNoteCheckpointStore.delete(sessionID: session.id)
        }

        // Last: the row is what the timeline is built from, so it is removed
        // only once everything derived from it is gone.
        try store.deleteRecordingSession(id: session.id)
        recordingSessions.removeAll { $0.id == session.id }
    }

    /// Persists what is left of a session after an irreversible step.
    ///
    /// This write is what makes the guarantee above hold, so it cannot be
    /// best-effort. If the row cannot be corrected it must not survive --
    /// leaving it would advertise a recording that has already been erased --
    /// so removal is attempted as the stronger fallback. Only a store that
    /// can neither update nor delete reaches the throw, and at that point
    /// nothing this method could do would help.
    private func reconcile(
        _ remaining: RecordingSession,
        afterDeleting session: RecordingSession
    ) throws {
        do {
            try store.saveSession(remaining)
            if let index = recordingSessions.firstIndex(where: { $0.id == remaining.id }) {
                recordingSessions[index] = remaining
            }
        } catch {
            try store.deleteRecordingSession(id: session.id)
            recordingSessions.removeAll { $0.id == session.id }
        }
    }

    /// A session that never produced a transcript -- shown in the timeline as
    /// "Audio unavailable" or "Needs transcription". These accumulate with no
    /// way to clear them, because every existing delete path is keyed on a
    /// DictationResult that this session does not have.
    @discardableResult
    func deleteRecoverableVoiceNote(_ session: RecordingSession) async -> Bool {
        // The timeline lists .recording, .transcriptionQueued and .transcribing
        // as recoverable, so a capture that is genuinely still running can
        // appear here. Deleting its artifacts underneath a live recorder or
        // transcription task would fail that work, or let it re-save the row
        // and resurrect a session the user was told had been deleted.
        guard !isCapturingVoiceNote(sessionID: session.id) else {
            clipboardStatusText = "Stop the recording first"
            clearClipboardStatusSoon()
            return false
        }

        do {
            try await discardVoiceNoteSession(session)
        } catch {
            clipboardStatusText = "Delete failed"
            clearClipboardStatusSoon()
            return false
        }

        clipboardStatusText = "Deleted"
        AppTelemetry.signal(
            "voice_note_deleted",
            parameters: [
                "state": session.audioFileName == nil ? "audio_unavailable" : "needs_transcription",
                "kind": session.kind.title
            ]
        )
        clearClipboardStatusSoon()
        scheduleICloudSyncAfterLocalChange(reason: "voice_note_deleted")
        return true
    }

    func deleteDictation(_ result: DictationResult) async {
        do {
            // The result is what history renders, so it goes first. If it
            // fails, nothing has been destroyed and the note is still whole and
            // retryable. Doing it last meant a failure here left a note in
            // history pointing at a session that had already been torn down.
            try store.deleteResult(result)
            if let session = recordingSession(for: result) {
                try await discardVoiceNoteSession(session)
            }
            dictationHistory.removeAll { $0.id == result.id || $0.requestID == result.requestID }
            if lastTranscript == result.text {
                lastTranscript = dictationHistory.first?.text ?? ""
            }
            clipboardStatusText = "Deleted"
            AppTelemetry.signal("dictation_deleted")
            clearClipboardStatusSoon()
            scheduleICloudSyncAfterLocalChange(reason: "dictation_deleted")
        } catch {
            clipboardStatusText = "Delete failed"
            clearClipboardStatusSoon()
        }
    }

    @discardableResult
    func deleteDictationAudio(sessionID: UUID) -> Bool {
        guard !isCapturingVoiceNote(sessionID: sessionID) else {
            clipboardStatusText = "Audio is in use"
            clearClipboardStatusSoon()
            return false
        }
        do {
            guard var session = try store.activeRecordingSession(id: sessionID),
                  let audioFileName = session.audioFileName
            else {
                clipboardStatusText = "Audio already removed"
                clearClipboardStatusSoon()
                return true
            }

            try store.deleteAudioFile(fileName: audioFileName)
            session.audioFileName = nil
            session.keepsAudioRecording = false
            session.protectedAudioUntilTranscriptCompletes = false
            session.hasDurableAudioCheckpoint = false
            session.lastTranscriptionFailureReason = .audioUnavailable
            try store.saveSession(session)
            if session.longFormThresholdSeconds != nil {
                Task {
                    try? await voiceNoteCheckpointStore.delete(sessionID: session.id)
                }
            }

            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            }

            clipboardStatusText = "Audio deleted"
            AppTelemetry.signal("dictation_audio_deleted")
            clearClipboardStatusSoon()
            return true
        } catch {
            clipboardStatusText = "Audio delete failed"
            clearClipboardStatusSoon()
            return false
        }
    }

    func updateVoiceNoteScratchpad(sessionID: UUID, text: String) {
        do {
            guard var session = try store.activeRecordingSession(id: sessionID),
                  session.kind != .meeting
            else { return }
            session.scratchpadText = text
            try store.saveSession(session)
            if activeSession?.id == sessionID {
                activeSession = session
            }
            if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
                recordingSessions[index] = session
            }
        } catch {
            clipboardStatusText = "Notes save failed"
            clearClipboardStatusSoon()
        }
    }

    func saveNotepadDocument(sessionID: UUID, text: String) {
        updateVoiceNoteScratchpad(sessionID: sessionID, text: text)
        guard let session = try? store.activeRecordingSession(id: sessionID),
              session.kind != .meeting,
              session.phase == .completed
        else { return }

        upsertNotepadResult(for: session, text: text)
    }

    func commitNotepadDocument(
        sessionID: UUID,
        text: String,
        replacing previousSessionID: UUID?
    ) {
        saveNotepadDocument(sessionID: sessionID, text: text)

        guard let previousSessionID,
              previousSessionID != sessionID,
              let previousSession = try? store.activeRecordingSession(id: previousSessionID)
        else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let previousResult = self.dictationHistory.first(where: {
                    $0.sessionID == previousSessionID
                }) {
                    try self.store.deleteResult(previousResult)
                    self.dictationHistory.removeAll {
                        $0.id == previousResult.id || $0.requestID == previousResult.requestID
                    }
                }
                try await self.discardVoiceNoteSession(previousSession)
                self.scheduleICloudSyncAfterLocalChange(reason: "notepad_segment_merged")
                AppTelemetry.signal("notepad_segment_merged")
            } catch {
                AppTelemetry.failure(
                    "notepad_segment_merge_failed",
                    domain: .persistence,
                    stage: "replace_previous_segment",
                    error: error
                )
            }
        }
    }

    func finishNotepad(sessionID: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty,
           let session = try? store.activeRecordingSession(id: sessionID),
           session.audioFileName == nil,
           transcript(for: session) == nil,
           !dictationHistory.contains(where: { $0.sessionID == sessionID }) {
            try? store.deleteRecordingSession(id: sessionID)
            recordingSessions.removeAll { $0.id == sessionID }
        } else {
            saveNotepadDocument(sessionID: sessionID, text: text)
        }
        dismissLongVoiceNote()
    }

    /// Discards every persisted segment belonging to the Notepad currently
    /// being edited. A new dictation burst temporarily coexists with the last
    /// completed segment, so cancelling only the recorder would leave the
    /// earlier document visible in history.
    func discardNotepad(sessionIDs: Set<UUID>) async {
        guard !sessionIDs.isEmpty else {
            presentedLongVoiceNoteSessionID = nil
            return
        }

        for sessionID in sessionIDs {
            cancelPipelinedNotepadTranscriptions(sessionID: sessionID)
        }

        if let activeSessionID = activeSession?.id,
           sessionIDs.contains(activeSessionID) {
            cancelActiveRecording()
        }

        var didFail = false
        for sessionID in sessionIDs {
            do {
                let persistedResults = try store.resultsHistory().filter {
                    $0.sessionID == sessionID
                }
                for result in persistedResults {
                    try store.deleteResult(result)
                    dictationHistory.removeAll {
                        $0.id == result.id || $0.requestID == result.requestID
                    }
                }

                if let session = try store.activeRecordingSession(id: sessionID) {
                    try await discardVoiceNoteSession(session)
                }
                removeCachedTranscript(for: sessionID)
            } catch {
                didFail = true
                AppTelemetry.failure(
                    "notepad_discard_failed",
                    domain: .persistence,
                    stage: "discard_segment",
                    error: error,
                    parameters: ["session_id": sessionID.uuidString]
                )
            }
        }

        presentedLongVoiceNoteSessionID = nil
        clipboardStatusText = didFail ? "Notepad delete failed" : "Notepad deleted"
        clearClipboardStatusSoon()
        if !didFail {
            scheduleICloudSyncAfterLocalChange(reason: "notepad_deleted")
            AppTelemetry.signal("notepad_deleted")
        }
    }

    private func upsertNotepadResult(for session: RecordingSession, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let requestID = session.requestID else { return }

        let existing = dictationHistory.first(where: { $0.sessionID == session.id })
        let result = DictationResult(
            id: existing?.id ?? UUID(),
            requestID: requestID,
            sessionID: session.id,
            text: text,
            createdAt: existing?.createdAt ?? session.createdAt,
            engineIdentifier: existing?.engineIdentifier
                ?? session.engineIdentifier
                ?? selectedTranscriptionModel.engineIdentifier,
            source: existing?.source ?? session.source
        )

        do {
            try store.saveResult(result)
            if let index = dictationHistory.firstIndex(where: { $0.id == result.id }) {
                dictationHistory[index] = result
            } else {
                dictationHistory.insert(result, at: 0)
            }
            lastTranscript = text
            scheduleICloudSyncAfterLocalChange(reason: "notepad_document_saved")
        } catch {
            clipboardStatusText = "Notepad save failed"
            clearClipboardStatusSoon()
        }
    }

    func keepVoiceNoteAudio(sessionID: UUID) {
        guard var session = try? store.activeRecordingSession(id: sessionID),
              session.kind != .meeting,
              session.audioFileName != nil
        else { return }
        session.keepsAudioRecording = true
        try? store.saveSession(session)
        if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
            recordingSessions[index] = session
        }
        clipboardStatusText = "Audio kept"
        clearClipboardStatusSoon()
    }

    func deleteVoiceNoteAudio(sessionID: UUID) {
        var primaryDeletionSucceeded = false
        do {
            if var session = try store.activeRecordingSession(id: sessionID),
               session.kind != .meeting {
                if let audioFileName = session.audioFileName {
                    try store.deleteAudioFile(fileName: audioFileName)
                }
                session.audioFileName = nil
                session.keepsAudioRecording = false
                session.protectedAudioUntilTranscriptCompletes = false
                session.hasDurableAudioCheckpoint = false
                session.lastTranscriptionFailureReason = .audioUnavailable
                session.errorMessage = "The saved audio was deleted."
                try store.saveSession(session)
                if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
                    recordingSessions[index] = session
                }
                primaryDeletionSucceeded = true
            }
        } catch {
            AppTelemetry.failure(
                "long_voice_note_audio_delete_failed",
                domain: .audio,
                stage: "continuous_audio_delete",
                error: error
            )
        }

        clipboardStatusText = primaryDeletionSucceeded ? "Deleting audio" : "Audio delete incomplete"
        let didDeletePrimaryAudio = primaryDeletionSucceeded
        let checkpointStore = voiceNoteCheckpointStore
        Task { @MainActor [weak self] in
            do {
                try await checkpointStore.delete(sessionID: sessionID)
                self?.clipboardStatusText = didDeletePrimaryAudio
                    ? "Audio deleted"
                    : "Audio delete incomplete"
            } catch {
                self?.clipboardStatusText = didDeletePrimaryAudio
                    ? "Audio deletion pending"
                    : "Audio delete incomplete"
                AppTelemetry.failure(
                    "long_voice_note_audio_delete_deferred",
                    domain: .audio,
                    stage: "checkpoint_delete",
                    error: error
                )
            }
            self?.clearClipboardStatusSoon()
        }
    }

    var canRetrySavedVoiceNote: Bool {
        isTranscriptionModelReady && !isRecording && !hasMeetingRecordingInProgress
            && !voiceNoteLifecycleState.isWorkActive
            && statusText != "Transcribing" && !isRemovingTranscriptionModel
    }

    func recoverVoiceNoteFromDashboard(_ session: RecordingSession) {
        if session.isLongForm {
            openLongVoiceNote(session)
        } else {
            retryVoiceNoteTranscription(sessionID: session.id)
        }
    }

    func retryVoiceNoteTranscription(sessionID: UUID) {
        transcribeSavedVoiceNote(sessionID: sessionID, isInitialImport: false)
    }

    private func transcribeSavedVoiceNote(sessionID: UUID, isInitialImport: Bool) {
        guard canRetrySavedVoiceNote, !isMeetingTranscribing,
              var session = try? store.activeRecordingSession(id: sessionID),
              (isInitialImport
                ? session.kind == .quickDictation && session.phase == .transcriptionQueued
                : session.canRetryVoiceNoteTranscription),
              let requestID = session.requestID,
              let audioFileName = session.audioFileName,
              let audioURL = try? store.audioFileURL(fileName: audioFileName)
        else { return }

        guard prepareVoiceNoteLifecycleForPersistedRetry(sessionID: sessionID) else { return }
        voiceNoteLifecycleRunner?.cancelAll()
        voiceNoteLifecycleRunner = VoiceNoteLifecycleRunner(
            sessionID: sessionID,
            requestID: requestID
        )
        guard let runnerID = voiceNoteLifecycleRunner?.id else { return }
        guard transitionVoiceNoteLifecycle(.retryRequested(sessionID)) else {
            finishVoiceNoteLifecycle(sessionID: sessionID)
            return
        }
        session.phase = .transcriptionQueued
        if !isInitialImport { session.transcriptionRetryCount += 1 }
        session.lastTranscriptionAttemptAt = .now
        session.errorMessage = nil
        try? store.saveSession(session)
        activeSession = session
        statusText = "Transcribing"
        requestHistoryRefresh()
        AppTelemetry.contextualSignal(
            "long_voice_note_transcription_retried",
            parameters: voiceNoteTelemetryParameters(session: session)
        )

        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let backgroundTaskID = beginTranscriptionBackgroundTask()
            defer { endTranscriptionBackgroundTask(matching: backgroundTaskID) }
            var session = session
            do {
                var usableURL = audioURL
                if !(await voiceNoteCheckpointStore.isReadableAudio(at: usableURL)) {
                    usableURL = try await voiceNoteCheckpointStore.reconstructAudio(
                        sessionID: sessionID,
                        destinationURL: audioURL
                    )
                }
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: sessionID,
                    requestID: requestID,
                    runnerID: runnerID
                ) else {
                    return
                }

                guard transitionVoiceNoteLifecycle(.transcriptionStarted(sessionID)) else {
                    return
                }
                session.phase = .transcribing
                try store.saveSession(session)
                activeSession = session
                statusText = "Transcribing"
                await engine.selectModel(selectedTranscriptionModel)
                let transcriptionURL = usableURL
                let outcome = try await runOfflineTranscriptionJob(
                    audioURL: transcriptionURL,
                    onProgress: { [weak self] _ in
                        guard let self,
                              self.isCurrentVoiceNoteLifecycle(
                                  sessionID: sessionID,
                                  requestID: requestID,
                                  runnerID: runnerID
                              )
                        else { return }
                        self.statusText = "Transcribing"
                    },
                    onTimeout: {}
                ) { [engine] progress in
                    try await engine.transcribe(audioURL: transcriptionURL, progress: progress)
                }
                guard case .completed(let rawText) = outcome else {
                    throw VoiceNoteRetryError.timeout
                }
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: sessionID,
                    requestID: requestID,
                    runnerID: runnerID
                ) else {
                    return
                }
                let text = postProcessTranscript(rawText)
                let existingTranscript = try? store.transcript(for: sessionID)
                let transcript = Transcript(
                    id: existingTranscript?.id ?? UUID(),
                    sessionID: sessionID,
                    text: text,
                    createdAt: existingTranscript?.createdAt ?? .now,
                    engineIdentifier: engine.identifier
                )
                try store.saveTranscript(transcript)
                cacheTranscript(transcript)

                session.phase = .completed
                session.endedAt = session.endedAt ?? .now
                session.transcriptID = transcript.id
                session.engineIdentifier = engine.identifier
                session.errorMessage = nil
                session.protectedAudioUntilTranscriptCompletes = false
                session.hasDurableAudioCheckpoint = false
                session.lastTranscriptionFailureReason = nil
                cleanupNonRetainedAudio(for: &session)
                try store.saveSession(session)
                try? await voiceNoteCheckpointStore.delete(sessionID: sessionID)

                let existingResult = try? store.result(for: requestID)
                let result = DictationResult(
                    id: existingResult?.id ?? UUID(),
                    requestID: requestID,
                    sessionID: sessionID,
                    text: text,
                    createdAt: session.createdAt,
                    engineIdentifier: engine.identifier,
                    source: session.source
                )
                try store.saveResult(result)
                scheduleICloudSyncAfterLocalChange(reason: "long_voice_note_recovered")
                activeSession = nil
                statusText = "Ready"
                finishVoiceNoteLifecycle(sessionID: sessionID)
                requestHistoryRefresh()
            } catch is CancellationError {
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: sessionID,
                    requestID: requestID,
                    runnerID: runnerID
                ) else {
                    return
                }
                session = await persistVoiceNoteFailure(
                    session,
                    reason: .interrupted,
                    message: "Your audio is safe. Transcription was interrupted.",
                    unavailableAudioMessage: "Transcription was interrupted and the audio could not be recovered."
                )
                activeSession = nil
                statusText = session.errorMessage ?? "Transcription interrupted"
                requestHistoryRefresh()
            } catch {
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: sessionID,
                    requestID: requestID,
                    runnerID: runnerID
                ) else {
                    return
                }
                let failureReason = voiceNoteFailureReason(for: error)
                session = await persistVoiceNoteFailure(
                    session,
                    reason: failureReason,
                    message: "Your audio is safe. We couldn't finish transcribing this note.",
                    unavailableAudioMessage: "We couldn't finish transcribing this note or recover its audio."
                )
                activeSession = nil
                statusText = session.errorMessage ?? "Transcription failed"
                requestHistoryRefresh()
                AppTelemetry.failure(
                    "long_voice_note_transcription_failed",
                    domain: .transcription,
                    stage: "retry",
                    error: error,
                    reason: failureReason.rawValue,
                    isTimeout: failureReason == .timeout,
                    parameters: voiceNoteTelemetryParameters(session: session)
                )
            }
        }
        voiceNoteLifecycleRunner?.transcriptionTask = task
    }

    @discardableResult
    func deleteMeeting(_ session: RecordingSession) -> Bool {
        guard !meetingLifecycleState.owns(sessionID: session.id),
              activeSession?.id != session.id
        else {
            clipboardStatusText = "Stop or discard the active meeting first"
            clearClipboardStatusSoon()
            return false
        }
        do {
            if let audioFileName = session.audioFileName {
                try? store.deleteAudioFile(fileName: audioFileName)
            }
            try store.deleteTranscript(for: session.id)
            removeCachedTranscript(for: session.id)
            try store.deleteRecordingSession(id: session.id)
            recordingSessions.removeAll { $0.id == session.id }
            clipboardStatusText = "Deleted"
            AppTelemetry.signal("meeting_deleted")
            clearClipboardStatusSoon()
            scheduleICloudSyncAfterLocalChange(reason: "meeting_deleted")
            return true
        } catch {
            clipboardStatusText = "Delete failed"
            clearClipboardStatusSoon()
            return false
        }
    }

    @discardableResult
    func deleteMeetingAudio(for session: RecordingSession) -> Bool {
        guard !meetingLifecycleState.owns(sessionID: session.id),
              activeSession?.id != session.id
        else {
            clipboardStatusText = "Stop the active meeting before deleting its audio"
            clearClipboardStatusSoon()
            return false
        }
        do {
            guard var storedSession = try store.activeRecordingSession(id: session.id),
                  storedSession.kind == .meeting,
                  let audioFileName = storedSession.audioFileName
            else {
                clipboardStatusText = "Audio already removed"
                clearClipboardStatusSoon()
                return true
            }

            try store.deleteAudioFile(fileName: audioFileName)
            storedSession.audioFileName = nil
            storedSession.keepsAudioRecording = false
            try store.saveSession(storedSession)

            if activeSession?.id == storedSession.id {
                activeSession = storedSession
            }
            if let index = recordingSessions.firstIndex(where: { $0.id == storedSession.id }) {
                recordingSessions[index] = storedSession
            } else {
                requestHistoryRefresh()
            }

            clipboardStatusText = "Audio deleted"
            AppTelemetry.signal("meeting_audio_deleted")
            clearClipboardStatusSoon()
            scheduleICloudSyncAfterLocalChange(reason: "meeting_audio_deleted")
            return true
        } catch {
            clipboardStatusText = "Audio delete failed"
            clearClipboardStatusSoon()
            return false
        }
    }

    func updateMeetingTitle(sessionID: UUID, title: String) {
        do {
            guard var session = try store.activeRecordingSession(id: sessionID),
                  session.kind == .meeting
            else { return }

            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            session.title = trimmedTitle.isEmpty ? session.kind.title : trimmedTitle
            try store.saveSession(session)
            if activeSession?.id == session.id {
                activeSession = session
            }
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            } else {
                requestHistoryRefresh()
            }
            clipboardStatusText = "Title updated"
            clearClipboardStatusSoon()
            scheduleICloudSyncAfterLocalChange(reason: "meeting_title_updated")
            AppTelemetry.signal("meeting_title_updated")
        } catch {
            clipboardStatusText = "Title update failed"
            clearClipboardStatusSoon()
        }
    }

    func updateMeetingManualNotes(sessionID: UUID, notes: String) {
        do {
            guard try store.updateMeetingManualNotes(sessionID: sessionID, manualNotes: notes) else {
                clipboardStatusText = "Notes save failed"
                clearClipboardStatusSoon()
                requestHistoryRefresh()
                return
            }

            if activeSession?.id == sessionID {
                activeSession?.manualNotes = notes
            }
            if let index = recordingSessions.firstIndex(where: { $0.id == sessionID }) {
                recordingSessions[index].manualNotes = notes
            } else {
                requestHistoryRefresh()
            }
            scheduleICloudSyncAfterLocalChange(reason: "meeting_manual_notes_updated")
            AppTelemetry.signal("meeting_manual_notes_updated")
        } catch {
            clipboardStatusText = "Notes save failed"
            clearClipboardStatusSoon()
        }
    }

    func copyTranscript(_ transcript: Transcript) {
        UIPasteboard.general.string = transcript.text
        clipboardStatusText = "Copied"
        AppTelemetry.signal("transcript_copied")

        clearClipboardStatusSoon()
    }

    func copyText(_ text: String, telemetryName: String) {
        UIPasteboard.general.string = text
        clipboardStatusText = "Copied"
        AppTelemetry.signal(telemetryName)

        clearClipboardStatusSoon()
    }

    func audioFileURL(for session: RecordingSession) -> URL? {
        guard let audioFileName = session.audioFileName,
              let audioURL = try? store.audioFileURL(fileName: audioFileName),
              FileManager.default.fileExists(atPath: audioURL.path)
        else { return nil }
        return audioURL
    }

    func recordingSession(for result: DictationResult) -> RecordingSession? {
        if let sessionID = result.sessionID {
            if let cachedSession = recordingSessions.first(where: { $0.id == sessionID }) {
                return cachedSession
            }
            if let session = try? store.activeRecordingSession(id: sessionID) {
                return session
            }
        }
        if let cachedSession = recordingSessions.first(where: { $0.requestID == result.requestID }) {
            return cachedSession
        }
        guard let stored = try? store.recordingSession(requestID: result.requestID) else { return nil }
        return try? store.activeRecordingSession(id: stored.id)
    }

    func meetingSession(id: UUID) -> RecordingSession? {
        if let cachedSession = recordingSessions.first(where: { $0.id == id && $0.kind == .meeting }) {
            return cachedSession
        }
        if let activeSession, activeSession.id == id, activeSession.kind == .meeting {
            return activeSession
        }
        guard let storedSession = try? store.activeRecordingSession(id: id),
              storedSession.kind == .meeting
        else { return nil }
        return storedSession
    }

    func audioFileURL(for result: DictationResult) -> URL? {
        guard let session = recordingSession(for: result),
              session.keepsAudioRecording,
              !session.startedAsNotepad,
              let audioFileName = session.audioFileName,
              let audioURL = try? store.audioFileURL(fileName: audioFileName),
              FileManager.default.fileExists(atPath: audioURL.path)
        else { return nil }
        return audioURL
    }

    private func clearClipboardStatusSoon() {
        let statusToClear = clipboardStatusText
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if self?.clipboardStatusText == statusToClear {
                self?.clipboardStatusText = nil
            }
        }
    }

    /// Foreground check: no keyboard mic session means no keyboard mic Island, whatever ended it
    /// (iOS can drop the session while the app is suspended, and an activity outlives its app). Cards that are
    /// stale, from another session, or not allowed by the switches go too, even while the session is live.
    func reconcileKeyboardMicActivity() {
        let liveSessionID = isKeyboardMicOn || isKeyboardSessionArmed ? keyboardMicSession.id : nil
        // A capture that took the mic from the session also resumes it afterwards: leave that Island alone.
        // A card the switches do not allow is never worth keeping, so that case sweeps regardless.
        let captureInFlight = isRecording || hasMeetingRecordingInProgress || activeRequest != nil
        if liveSessionID == nil, captureInFlight, keyboardMicActivity.cardsAllowed { return }
        Task { await keyboardMicActivity.removeOrphanedActivities(liveSessionID: liveSessionID) }
    }

    func applyLiveActivityPreferences() {
        Task {
            await liveActivityController.endDisabledActivities()
            let sessionID = keyboardMicSession.id
            // Ends every keyboard mic card first when a switch is off; a card that is allowed is started below.
            await keyboardMicActivity.removeOrphanedActivities(liveSessionID: isKeyboardMicOn ? sessionID : nil)
            if let sessionID, isKeyboardMicOn {
                keyboardMicActivity.start(sessionID: sessionID, isRecording: isRecording)
            }
        }
    }

    func syncICloudTextIfEnabled(reason: String = "manual") {
        let intent: MuesliCKSyncIntent = reason == "foreground"
            ? Self.foregroundSyncIntent(hasPendingUploads: (try? store.hasTextRecordsNeedingSync()) ?? false)
            : .manual
        requestICloudTextSync(intent: intent, reason: reason)
    }

    /// The keyboard saves dictations it cannot upload itself, so a foreground
    /// sync also sends whatever is waiting. Checking the store, not the
    /// in-memory history, keeps this independent of which view reloaded first.
    nonisolated static func foregroundSyncIntent(hasPendingUploads: Bool) -> MuesliCKSyncIntent {
        hasPendingUploads ? .manual : .fetch
    }

    private func requestICloudTextSync(
        intent: MuesliCKSyncIntent,
        reason: String
    ) {
        guard MuesliPreferences.iCloudSyncEnabled else {
            iCloudSyncStatusText = "iCloud sync is off."
            isICloudSyncInProgress = false
            return
        }
        guard iCloudSyncTask == nil else {
            isICloudSyncInProgress = true
            pendingICloudSyncIntent.formUnion(intent)
            pendingICloudSyncReason = reason
            return
        }
        isICloudSyncInProgress = true
        iCloudSyncStatusText = "Syncing through private iCloud..."
        let syncGeneration = iCloudSyncGeneration
        iCloudSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: ICloudTextSyncResult
                if intent == .manual {
                    result = try await self.iCloudSyncRuntime.syncManually()
                } else if intent == .send {
                    result = try await self.iCloudSyncRuntime.sendLocalChanges()
                } else {
                    result = try await self.iCloudSyncRuntime.fetchRemoteChanges()
                }
                guard syncGeneration == self.iCloudSyncGeneration else { return }
                self.iCloudSyncTask = nil
                self.isICloudSyncInProgress = false
                let remoteDeviceName = MuesliBridgeDeviceIdentity.remoteDeviceDisplayName
                if result.downloaded > 0 {
                    self.iCloudSyncStatusText = "Synced with \(remoteDeviceName ?? "your Mac")."
                    AppTelemetry.signal(
                        "bridge_remote_records_seen",
                        parameters: ["platform": "ios", "count": "\(result.downloaded)"]
                    )
                } else if result.uploaded > 0 {
                    self.iCloudSyncStatusText = remoteDeviceName.map { "Synced with \($0)." }
                        ?? "Synced with private iCloud."
                } else {
                    self.iCloudSyncStatusText = remoteDeviceName.map { "All text is up to date with \($0)." }
                        ?? "All text is up to date."
                }
                AppTelemetry.signal(
                    "icloud_text_sync_completed",
                    parameters: ["reason": reason]
                )
                if reason == "onboarding_bridge" || reason == "settings_toggle" {
                    AppTelemetry.signal(
                        "bridge_enable_completed",
                        parameters: ["platform": "ios", "source": reason]
                    )
                }
                if self.shouldForceBridgeDeviceRefresh(for: reason) {
                    Task {
                        await self.iCloudSyncRuntime.refreshBridgeDevice(forceRefresh: true)
                    }
                }
                self.runPendingICloudSyncIfNeeded()
            } catch {
                guard syncGeneration == self.iCloudSyncGeneration else { return }
                self.iCloudSyncTask = nil
                self.isICloudSyncInProgress = false
                self.iCloudSyncStatusText = "Sync failed: \(error.localizedDescription)"
                AppTelemetry.failure(
                    "icloud_text_sync_failed",
                    domain: .cloudSync,
                    stage: "sync",
                    error: error,
                    reason: reason
                )
                if reason == "onboarding_bridge" || reason == "settings_toggle" {
                    AppTelemetry.failure(
                        "bridge_enable_failed",
                        domain: .cloudSync,
                        stage: "bridge_enable",
                        error: error,
                        reason: reason,
                        parameters: ["platform": "ios", "source": reason]
                    )
                }
                self.runPendingICloudSyncIfNeeded()
            }
        }
    }

    func disableICloudTextSync() {
        iCloudSyncGeneration += 1
        iCloudRemoteRefreshTask?.cancel()
        iCloudRemoteRefreshTask = nil
        iCloudSyncTask?.cancel()
        iCloudSyncTask = nil
        pendingICloudSyncIntent = []
        pendingICloudSyncReason = nil
        isICloudSyncInProgress = false
        iCloudSyncStatusText = "iCloud sync is off."
        Task { await iCloudSyncRuntime.cancel() }
    }

    private func scheduleHistoryRefreshAfterRemoteChanges() {
        guard UIApplication.shared.applicationState == .active else { return }
        iCloudRemoteRefreshTask?.cancel()
        iCloudRemoteRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.iCloudRemoteRefreshTask = nil
            self?.requestHistoryRefresh()
        }
    }

    private func updateICloudSyncProgress(_ progress: MuesliCKSyncProgress) {
        guard MuesliPreferences.iCloudSyncEnabled else { return }
        switch progress {
        case .preparing:
            iCloudSyncStatusText = "Preparing private iCloud..."
        case .fetching:
            iCloudSyncStatusText = "Checking iCloud for changes..."
        case .downloading(let count):
            iCloudSyncStatusText = "Applied \(count) iCloud changes..."
        case .uploading(let count):
            iCloudSyncStatusText = count > 0
                ? "Uploaded \(count) local changes..."
                : "Uploading local changes..."
        }
    }

    private func scheduleICloudSyncAfterLocalChange(reason: String) {
        guard MuesliPreferences.iCloudSyncEnabled else { return }
        requestICloudTextSync(intent: .send, reason: reason)
    }

    private func runPendingICloudSyncIfNeeded() {
        guard let reason = pendingICloudSyncReason,
              !pendingICloudSyncIntent.isEmpty else { return }
        let intent = pendingICloudSyncIntent
        pendingICloudSyncIntent = []
        pendingICloudSyncReason = nil
        requestICloudTextSync(intent: intent, reason: reason)
    }

    private func shouldForceBridgeDeviceRefresh(for reason: String) -> Bool {
        switch reason {
        case "bridge_qr_existing",
             "home_manual",
             "onboarding_bridge",
             "settings_manual",
             "settings_qr",
             "settings_toggle":
            return true
        default:
            return false
        }
    }

    func setKeyboardAutocorrectEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: MuesliPreferences.keyboardAutocorrectKey)
        publishKeyboardTypingSettings()
    }

    func setKeyboardLiveTypingEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: MuesliPreferences.keyboardLiveTypingKey)
        publishKeyboardTypingSettings()
    }

    func setKeyboardLayout(_ layout: KeyboardLayout) {
        UserDefaults.standard.set(layout.rawValue, forKey: MuesliPreferences.keyboardLayoutKey)
        publishKeyboardTypingSettings()
    }

    func setKeyboardDictatePanelWhileRecording(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: MuesliPreferences.keyboardDictatePanelWhileRecordingKey)
        publishKeyboardTypingSettings()
    }

    /// Hands the keyboard its typing settings. Without Full Access the keyboard cannot read them and
    /// autocorrect and live typing stay on, the layout stays Full and the Type page stays up while recording,
    /// their defaults.
    private func publishKeyboardTypingSettings() {
        try? store.saveKeyboardTypingSettings(
            KeyboardTypingSettings(
                autocorrect: MuesliPreferences.keyboardAutocorrectEnabled,
                liveTyping: MuesliPreferences.keyboardLiveTypingEnabled,
                layout: MuesliPreferences.keyboardLayout,
                showsDictatePanelWhileRecording: MuesliPreferences.keyboardDictatePanelWhileRecordingEnabled
            )
        )
    }

    func setKeyboardSessionModeEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: MuesliPreferences.keyboardSessionModeKey)
        KeyboardDiagnosticsLog.record("keyboard.persistencePreferenceChanged", ["enabled": String(enabled)])
        if enabled {
            Task { await startKeyboardSessionMode() }
        } else {
            let sessionID = keyboardMicSession.id
            Task {
                guard !MuesliPreferences.keyboardSessionModeEnabled else { return }
                await turnOffKeyboardMic(sessionID: sessionID)
            }
        }
    }

    @discardableResult
    func turnOffKeyboardMic(sessionID: UUID? = nil) async -> Bool {
        // A stale Island must never stop a newer session or an unrelated capture.
        if let sessionID, !keyboardMicSession.owns(sessionID) {
            await keyboardMicActivity.end(sessionID: sessionID)
            return true
        }
        let endingID = keyboardMicSession.id
        transitionKeyboardSession(.micStopped)
        if let command = try? store.pendingCommand(), command.action == .start {
            try? store.clearPendingCommand(ifMatching: command)
        }
        keyboardSessionRetryTask?.cancel()
        keyboardSessionRetryTask = nil
        keyboardSessionRetryAttempt = 0
        if isRecording, let request = activeRequest, usesPersistentKeyboardSession(for: request.id) {
            if let session = activeSession, pipelinedNotepadSessionIDs.contains(session.id) {
                stopPipelinedNotepadRecording()
            } else {
                stopRecording(requestID: request.id)
            }
        }
        stopKeyboardSessionMode(reason: .turnedOff)
        if let endingID { await keyboardMicActivity.end(sessionID: endingID) }
        return !keyboardSessionKeeper.isRunning
    }

    func startKeyboardSessionMode() async {
        guard MuesliPreferences.keyboardSessionModeEnabled,
              !isRecording, !hasMeetingRecordingInProgress else { return }
        let sessionID = beginKeyboardMicSession()
        guard !isKeyboardSessionArmed else {
            prewarmModelIfNeeded(.keyboardSession)
            if !isRecording, !hasMeetingRecordingInProgress, activeRequest == nil {
                _ = await ensureKeyboardSessionKeeperRunning(publishReady: true)
            }
            let isReady = canStartKeyboardRequestsInBackground
            saveKeyboardRuntimeStatus(
                isActive: isKeyboardHotMicEngineReady || isRecording || activeRequest != nil,
                activeRequestID: activeRequest?.id,
                phase: isRecording ? .recording : .idle,
                message: isRecording ? "Listening" : (isReady ? "Keyboard session ready" : "Mic session warming up"),
                supportsBackgroundStart: isReady
            )
            return
        }

        transitionKeyboardSession(.startRequested)
        do {
            try await keyboardSessionKeeper.start()
            guard keyboardMicSession.owns(sessionID) else { return }
            guard !abortKeyboardSessionStartIfModeDisabled() else { return }
            guard await keyboardSessionKeeper.waitUntilCanAcceptStartCommand() else {
                throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session input")
            }
            guard keyboardMicSession.owns(sessionID), !abortKeyboardSessionStartIfModeDisabled() else { return }
            keyboardMicActivity.start(sessionID: sessionID, isRecording: false)
            keyboardSessionRetryTask?.cancel()
            keyboardSessionRetryTask = nil
            keyboardSessionRetryAttempt = 0
            prewarmModelIfNeeded(.keyboardSession)
            transitionKeyboardSession(.startSucceeded)
            saveKeyboardRuntimeStatus(
                isActive: true,
                activeRequestID: nil,
                phase: .idle,
                message: "Keyboard session ready",
                supportsBackgroundStart: true
            )
            AppTelemetry.signal("keyboard_session_started")
        } catch {
            guard keyboardMicSession.owns(sessionID) else { return }
            let isRecoverable = isRecoverableKeyboardSessionError(error)
            if isRecoverable {
                transitionKeyboardSession(.retryScheduled(message: Self.keyboardSessionRetryMessage))
                scheduleKeyboardSessionRetry()
            } else {
                keyboardSessionRetryAttempt = 0
                transitionKeyboardSession(.startFailed(message: error.localizedDescription, recoverable: false))
            }
            saveKeyboardRuntimeStatus(
                isActive: false,
                activeRequestID: nil,
                phase: .failed,
                message: isRecoverable ? Self.keyboardSessionRetryMessage : error.localizedDescription
            )
            AppTelemetry.failure(
                "keyboard_session_failed",
                domain: .keyboardSession,
                stage: "start",
                error: error,
                parameters: ["recoverable": isRecoverable ? "true" : "false"]
            )
        }
    }

    @discardableResult
    private func abortKeyboardSessionStartIfModeDisabled() -> Bool {
        guard !MuesliPreferences.keyboardSessionModeEnabled || keyboardMicSession.isPaused else { return false }

        keyboardSessionRetryTask?.cancel()
        keyboardSessionRetryTask = nil
        keyboardSessionRetryAttempt = 0
        keyboardSessionKeeper.stop(deactivateSession: !isRecording && !hasMeetingRecordingInProgress)
        transitionKeyboardSession(.stop(.turnedOff))
        saveKeyboardRuntimeStatus(
            isActive: false,
            activeRequestID: activeRequest?.id,
            phase: activeRequest == nil ? .idle : .recording,
            message: KeyboardSessionStopReason.turnedOff.message
        )
        return true
    }

    private func stopKeyboardSessionMode(reason: KeyboardSessionStopReason = .stopped) {
        keyboardSessionRetryTask?.cancel()
        keyboardSessionRetryTask = nil
        keyboardSessionRetryAttempt = 0
        // Releasing standby must not discard an in-flight transcript handoff.
        transitionKeyboardSession(.standbyStopped(
            preserveHandoff: isKeyboardHandoffActive && activeRequest != nil
        ))
        keyboardSessionKeeper.stop(deactivateSession: !isRecording && !hasMeetingRecordingInProgress)
        saveKeyboardRuntimeStatus(
            isActive: false,
            activeRequestID: activeRequest?.id,
            phase: activeRequest == nil ? .idle : (isRecording ? .recording : .transcribing),
            message: reason.message
        )

        AppTelemetry.signal("keyboard_session_stopped", parameters: ["reason": reason.message])
    }

    private func isRecoverableKeyboardSessionError(_ error: Error) -> Bool {
        if case AudioRecorder.RecordingError.microphonePermissionDenied = error {
            return false
        }
        return true
    }

    private func setUsesPersistentKeyboardSession(_ usesKeyboardSession: Bool, for requestID: UUID) {
        if usesKeyboardSession {
            persistentKeyboardSessionRequestIDs.insert(requestID)
        } else {
            persistentKeyboardSessionRequestIDs.remove(requestID)
        }
    }

    private func usesPersistentKeyboardSession(for requestID: UUID) -> Bool {
        persistentKeyboardSessionRequestIDs.contains(requestID)
    }

    private func clearPersistentKeyboardSessionRoute(for requestID: UUID) {
        persistentKeyboardSessionRequestIDs.remove(requestID)
    }

    func transcript(for session: RecordingSession) -> Transcript? {
        transcriptCache[session.id]
    }

    func saveOnboardingProfile(name: String, useCase: OnboardingUseCase) {
        userName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedUseCase = useCase
        UserDefaults.standard.set(userName, forKey: Self.userNameKey)
        UserDefaults.standard.set(useCase.rawValue, forKey: Self.useCaseKey)
        AppTelemetry.signal(
            "onboarding_profile_saved",
            parameters: [
                "has_name": userName.isEmpty ? "false" : "true",
                "use_case": useCase.rawValue
            ]
        )
    }

    func prepareModelForOnboarding() {
        prepareSelectedModel(reason: "onboarding")
    }

    func prepareModel() {
        UserDefaults.standard.removeObject(
            forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey
        )
        prepareSelectedModel(reason: "retry")
    }

    func cancelModelDownload() {
        guard modelPreparation.phase == .downloading else { return }
        let model = selectedTranscriptionModel
        modelPreparationTask?.cancel()
        modelPreparationTask = nil
        modelPrewarmTask?.cancel()
        modelPrewarmTask = nil
        UserDefaults.standard.set(
            model.rawValue,
            forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey
        )
        modelPreparation = ModelPreparationState(
            phase: .idle,
            progress: nil,
            status: "Download stopped",
            detail: "Tap Download to try again or choose another model."
        )
        Task { await ModelBackgroundDownloadService.shared.cancelDownload(for: model) }
        AppTelemetry.signal(
            "model_download_cancelled",
            parameters: ["engine": model.engineIdentifier]
        )
        publishKeyboardModelCatalog()
    }

    func selectTranscriptionModel(_ model: LocalTranscriptionModel) {
        UserDefaults.standard.removeObject(
            forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey
        )
        if selectedTranscriptionModel == model {
            guard !modelPreparation.isReady, !modelPreparation.isPreparing else { return }
            modelPreparation = ModelPreparationState(
                status: "\(model.shortName) is not downloaded",
                detail: model.detail
            )
            automaticallyPrepareSelectedModelIfNeeded()
            return
        }
        selectedTranscriptionModel = model
    }

    private var isAdoptingKeyboardModelPick = false

    private var canSelectTranscriptionModelsFromKeyboard: Bool {
        !isRecording
            && !hasMeetingRecordingInProgress
            && !isMeetingTranscribing
            && !voiceNoteLifecycleState.isWorkActive
            && !keyboardSessionState.isWorkflowActive
            && activeRequest == nil
            && statusText != "Transcribing"
            && !isRemovingTranscriptionModel
    }

    private func publishKeyboardModelCatalog() {
        let pendingRequest = try? store.keyboardModelSelectionRequest()
        if !isAdoptingKeyboardModelPick,
           canSelectTranscriptionModelsFromKeyboard,
           pendingRequest != nil {
            // A keyboard pick waited for the app to become idle.
            processPendingKeyboardModelSelection()
            return
        }
        // A keyboard pick the app can't adopt yet (busy recording, or its
        // clear failed) stays the keyboard's selection; publishing the app's
        // older choice would switch the keyboard back.
        let pendingPick = pendingRequest
            .flatMap { LocalTranscriptionModel(rawValue: $0.modelRawValue) }
            .flatMap { $0.isDownloaded ? $0 : nil }
        let catalog = KeyboardTranscriptionModelCatalog(
            selectedRawValue: pendingPick?.rawValue ?? selectedTranscriptionModel.rawValue,
            models: LocalTranscriptionModel.availableModels.map(\.keyboardCatalogOption),
            canSelectModels: canSelectTranscriptionModelsFromKeyboard
        )
        // Every session transition republishes this; a catalog the keyboard already has is not news.
        if let last = lastPublishedKeyboardModelCatalog,
           last.selectedRawValue == catalog.selectedRawValue,
           last.models == catalog.models,
           last.canSelectModels == catalog.canSelectModels {
            return
        }
        lastPublishedKeyboardModelCatalog = catalog
        try? store.saveKeyboardModelCatalog(catalog)
    }

    /// The keyboard switches models itself (it dictates without the app), so
    /// its pick is the user's current choice: adopt it whenever the app next
    /// runs, however old. While the app is busy recording or transcribing,
    /// the request waits rather than being dropped.
    private func processPendingKeyboardModelSelection() {
        guard !isAdoptingKeyboardModelPick,
              let request = try? store.keyboardModelSelectionRequest(),
              canSelectTranscriptionModelsFromKeyboard else { return }
        // Publishing below must not adopt again: if clearing fails, the same
        // request would be found and adopted in an endless loop.
        isAdoptingKeyboardModelPick = true
        defer { isAdoptingKeyboardModelPick = false }
        // Leave the request for a later attempt if it can't be cleared, and
        // leave a newer pick alone; its own event adopts it.
        guard (try? store.clearKeyboardModelSelectionRequest(id: request.id)) == true else {
            // Still publish (the guard above stops re-adoption): the catalog
            // keeps the pending pick selected until it can be adopted.
            publishKeyboardModelCatalog()
            return
        }

        guard let model = LocalTranscriptionModel(rawValue: request.modelRawValue),
              model.isDownloaded
        else {
            publishKeyboardModelCatalog()
            return
        }

        if selectedTranscriptionModel != model {
            AppTelemetry.signal(
                "keyboard_transcription_model_selected",
                parameters: ["engine": model.engineIdentifier]
            )
            selectTranscriptionModel(model)
        } else {
            publishKeyboardModelCatalog()
        }
    }

    func removeDownloadedModel(_ model: LocalTranscriptionModel) async throws {
        guard canRemoveDownloadedModels else {
            throw TranscriptionModelRemovalError.modelInUse
        }

        isRemovingTranscriptionModel = true
        defer {
            refreshDownloadedModels()
            isRemovingTranscriptionModel = false
            publishKeyboardModelCatalog()
        }

        if selectedTranscriptionModel == model {
            modelPreparationTask?.cancel()
            modelPreparationTask = nil
            modelPrewarmTask?.cancel()
            modelPrewarmTask = nil
            await engine.unloadModel(model)
        }
        // Removed files are a fresh start: the next download is the first load again.
        modelPrewarmHistory.reset(modelID: model.rawValue)

        if model == .parakeetRealtimeEou120m {
            releaseDedicatedLivePreviewEngine()
        }

        try await Task.detached(priority: .userInitiated) {
            try ModelBackgroundDownloadService.removeDownloadedModel(model)
        }.value

        if selectedTranscriptionModel == model {
            UserDefaults.standard.set(
                model.rawValue,
                forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey
            )
            modelPreparation = ModelPreparationState(
                status: "\(model.shortName) removed",
                detail: "Select this model again when you want to download it."
            )
        }

        AppTelemetry.signal(
            "transcription_model_removed",
            parameters: [
                "engine": model.engineIdentifier,
                "was_active": selectedTranscriptionModel == model ? "true" : "false",
            ]
        )
        publishKeyboardModelCatalog()
    }

    private func automaticallyPrepareSelectedModelIfNeeded() {
        #if DEBUG
        guard !Self.shouldSkipModelPrewarmForTesting() else { return }
        #endif
        guard hasCompletedOnboarding else { return }
        guard !isSelectedModelDownloadSuppressed else { return }
        prepareSelectedModel(reason: "selection")
    }

    private func prepareSelectedModel(reason: String) {
        guard !isRemovingTranscriptionModel else { return }
        guard !modelPreparation.isPreparing, !modelPreparation.isReady else { return }

        let model = selectedTranscriptionModel
        // Everything but the automatic warm-up is somebody asking: onboarding, a Retry, a new selection, the
        // keyboard's prepare trip. A load like that is never refused by the automatic wait, and a success clears it.
        let userInitiated = !reason.hasPrefix("prewarm_")
        modelPreparationTask?.cancel()
        modelPreparation = ModelPreparationState(
            phase: model.isDownloaded ? .preparing : .downloading,
            progress: nil,
            status: model.isDownloaded ? "Loading model into memory..." : "Checking model files...",
            detail: model.shortName
        )
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-model-progress") {
            // Exercise the picker during a transfer without downloading a model in UI tests.
            modelPreparationTask = Task {
                for percent in 1...100 {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    modelBackgroundDownloadDidUpdate(model: model, progress: Double(percent) / 100,
                                                     detail: "\(percent)% downloaded", transfer: nil)
                }
            }
            return
        }
        #endif
        AppTelemetry.signal(
            "model_prepare_started",
            parameters: [
                "engine": model.engineIdentifier,
                "reason": reason,
            ]
        )

        let coordinator = self
        modelPreparationTask = Task { [engine, model] in
            do {
                await engine.selectModel(model)
                let didStartBackgroundDownload = try await ModelBackgroundDownloadService.shared.startDownload(for: model)
                if didStartBackgroundDownload {
                    await MainActor.run {
                        if coordinator.selectedTranscriptionModel == model {
                            coordinator.modelPreparationTask = nil
                        }
                    }
                    return
                }
                let loadStart = SuspendingClock.now
                await MainActor.run { coordinator.loadWillStart(model) }
                try await engine.prepare { progress, status in
                    Task { @MainActor in
                        coordinator.applyModelPreparationProgress(progress, status: status, model: model)
                    }
                }
                let loadSeconds = (SuspendingClock.now - loadStart).totalSeconds

                await MainActor.run {
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.loadDidFinish(model, seconds: loadSeconds, userInitiated: userInitiated)
                    coordinator.finishModelPreparation(for: model)
                }
            } catch is CancellationError {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    if coordinator.selectedTranscriptionModel == model {
                        coordinator.modelPreparationTask = nil
                    }
                }
            } catch {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.modelPreparationTask = nil
                    coordinator.modelPreparation = ModelPreparationState.failed(error)
                    AppTelemetry.failure(
                        "model_prepare_failed",
                        domain: .model,
                        stage: "prepare",
                        error: error,
                        parameters: ["engine": model.engineIdentifier]
                    )
                }
            }
        }
    }

    // MARK: Readiness

    private func loadWillStart(_ model: LocalTranscriptionModel) {
        modelPrewarmHistory.markLoadStarted(modelID: model.rawValue, boot: boot.id, now: Date(), stamp: boot.stamp.loadKey)
    }

    private func loadDidFinish(_ model: LocalTranscriptionModel, seconds: TimeInterval, userInitiated: Bool) {
        modelPrewarmHistory.recordLoad(
            modelID: model.rawValue, seconds: seconds, now: Date(), stamp: boot.stamp.loadKey, userInitiated: userInitiated
        )
    }

    private func loadDidEnd(_ model: LocalTranscriptionModel) {
        modelPrewarmHistory.markLoadFinished(modelID: model.rawValue)
    }

    private func modelPreparationDidChange(from old: ModelPreparationState) {
        if modelPreparation.phase != old.phase {
            switch modelPreparation.phase {
            case .preparing:
                modelLoadStartedAt = Date()
                modelFailure = nil
            case .downloading:
                modelFailure = nil
            case .failed:
                modelFailure = old.phase == .downloading ? .downloadFailed : .loadFailed
            case .idle, .ready:
                break
            }
        }
        publishReadiness()
        advancePrepareTrip()
    }

    /// What the speech model is doing, as the keyboard should hear it.
    func currentReadinessModelState() -> ReadinessModelState {
        let model = selectedTranscriptionModel
        let phase = modelPreparation.phase.kind
        // Only an idle model needs the disk and the history; a model in motion is described by its progress.
        let isIdle = phase == .idle
        return ModelReadinessResolver.resolve(
            phase: phase,
            progress: modelPreparation.progress,
            loadStartedAt: modelLoadStartedAt,
            failure: modelFailure,
            isDownloaded: isIdle ? model.isDownloaded : true,
            history: isIdle ? modelPrewarmHistory.history(for: model.rawValue) : ModelPrewarmHistory(modelID: model.rawValue),
            stamp: boot.stamp.loadKey,
            now: Date()
        )
    }

    /// The mic session as the keyboard needs it: ready means a start command will be taken.
    private func currentReadinessMicState() -> ReadinessMicState {
        if isRecording { return .recording }
        // Ready needs a registered mic session as well as a running engine: the engine alone is not a session
        // the keyboard can start into.
        if isKeyboardMicOn, isKeyboardHotMicEngineReady { return .ready }
        if keyboardSessionState.phase == .arming { return .starting }
        return .off
    }

    private func publishReadiness() {
        readinessPublisher.update(model: currentReadinessModelState(), mic: currentReadinessMicState())
    }

    /// Ends any request whose owner is not this boot, before the keyboard can read it as live. A keyboard that
    /// asked a moment ago and an app that is still launching are not abandoned: the start is young, and the
    /// URL that launched this boot is about to adopt it. Recoverable audio is not touched here: it is kept for
    /// retry by `recoverLongVoiceNotesOnLaunch`, whatever happens to the handoff row.
    func reconcileAbandonedRequests(reason: String) {
        if let status = try? store.keyboardRuntimeStatus(),
           status.activeRequestID != nil || status.phase != .idle {
            // The last boot's runtime status named a request. This boot has not published one.
            if reason == "launch" { try? store.clearKeyboardRuntimeStatus() }
        }
        guard let state = try? store.keyboardHandoffState(), let requestID = state.requestID else { return }
        let liveness = AppLiveness(liveBootID: boot.id, recordedBootID: boot.id, heartbeatAge: 0)
        let verdict = RequestOwnershipPolicy.evaluate(
            phase: state.phase.kind, owner: state.ownerBootID, updatedAt: state.updatedAt, liveness: liveness, now: Date()
        )
        // A request this boot owns but holds nothing for (no request in memory, no recorder starting) is a zombie:
        // it can only be left over from a lifecycle that ended without saying so. Only judged when the user is
        // here, never mid-start.
        let isUserHere = reason == "open" || reason == "prepare"
        let ownerless = isUserHere && state.ownerBootID == boot.id && activeRequest?.id != requestID
            && !recordingStartupInProgress && !isRecording
            && [.recordingStarted, .stopAcknowledged, .audioSaved, .transcribingStarted].contains(state.phase)
        // This boot is the live app, so a keyboard start older than its bound that nobody adopted reads as "stalled".
        // At launch and on a visit, this boot is the one that would have adopted it, and it did not.
        let unadoptedAndOld: Bool = {
            guard case .stalled = verdict else { return false }
            return state.ownerBootID == nil && [.startRequested, .stopRequested, .cancelRequested].contains(state.phase)
        }()
        let why: AbandonReason
        if case let .abandoned(found) = verdict {
            why = found
        } else if unadoptedAndOld {
            why = .ownerLost
        } else if ownerless {
            why = .ownerLost
        } else {
            return
        }
        guard (try? store.abandonRequest(requestID, expectedOwner: state.ownerBootID, reason: why)) == true else { return }
        var detail = [
            "request": String(requestID.uuidString.prefix(8).lowercased()),
            "reason": why.rawValue,
            "phase": state.phase.rawValue,
            "trigger": reason,
        ]
        if let owner = state.ownerBootID { detail["boot"] = owner.uuidString }
        KeyboardDiagnosticsLog.record("request.abandoned", detail)
    }

    // MARK: The prepare trip

    /// The keyboard sent the user here because dictation is not ready. Load the model now, as a user's request
    /// (the automatic wait does not apply), and keep the process alive while it loads.
    func beginPrepareTrip() {
        guard hasCompletedOnboarding else { return }
        reconcileAbandonedRequests(reason: "prepare")
        prepareTrip = PrepareTrip(id: UUID(), startedAt: Date())
        KeyboardDiagnosticsLog.record("prepare.started", ["model_state": currentReadinessModelState().code])
        refreshNotificationPermission()
        startUserRequestedModelLoad()
        // Arming the mic session first is what lets iOS keep the app running if the user swipes back while the
        // model compiles; without it the load stops with the app and the keyboard shows Open Muesli again.
        if MuesliPreferences.keyboardSessionModeEnabled, !isTestHost {
            Task { await startKeyboardSessionMode() }
        }
        advancePrepareTrip()
    }

    /// A test host must not open a real mic engine: the simulator's audio server can time out in
    /// `engine.inputNode` and CoreAudio aborts the process.
    private var isTestHost: Bool {
        #if DEBUG
        Self.shouldSkipModelPrewarmForTesting()
        #else
        false
        #endif
    }

    private func startUserRequestedModelLoad() {
        #if DEBUG
        guard !Self.shouldSkipModelPrewarmForTesting() else { return }
        #endif
        guard !isSelectedModelDownloadSuppressed else { return }
        let inFlight = modelPrewarmTask != nil || modelPreparationTask != nil || modelPreparation.isPreparing
        switch prewarmDecision(for: .userRequested, loadInFlight: inFlight) {
        case .skip:
            return
        case .download, .load:
            prepareSelectedModel(reason: "keyboard_prepare")
        }
    }

    /// The Retry or Download button on the Preparing screen.
    func retryPrepareTrip() {
        guard prepareTrip != nil else { return }
        UserDefaults.standard.removeObject(forKey: MuesliPreferences.manuallyRemovedTranscriptionModelKey)
        prepareTrip = PrepareTrip(id: UUID(), startedAt: Date(), hostAppName: prepareTrip?.hostAppName)
        modelFailure = nil
        if modelPreparation.phase == .failed { modelPreparation = ModelPreparationState() }
        startUserRequestedModelLoad()
        advancePrepareTrip()
    }

    func dismissPrepareTrip() {
        prepareTrip = nil
    }

    /// Called when the app goes to the background: a finished trip has said its piece.
    func prepareTripDidEnterBackground() {
        if prepareTrip?.isFinished == true { prepareTrip = nil }
        refreshNotificationPermission()
    }

    var prepareTripPresentation: PrepareTripPresentation? {
        prepareTrip.map { PrepareTripPresentation.make(trip: $0, model: currentReadinessModelState(), now: Date()) }
    }

    private func advancePrepareTrip() {
        guard var trip = prepareTrip else { return }
        let wasFinished = trip.isFinished
        let effect = trip.apply(
            model: currentReadinessModelState(),
            now: Date(),
            isAppActive: UIApplication.shared.applicationState == .active,
            notificationsAllowed: notificationsAllowedForPrepare
        )
        guard trip != prepareTrip else { return }
        prepareTrip = trip
        if trip.isFinished, !wasFinished {
            KeyboardDiagnosticsLog.record("prepare.finished", [
                "trip_outcome": Self.prepareOutcomeCode(trip.outcome),
                "elapsed_ms": String(Int(Date().timeIntervalSince(trip.startedAt) * 1_000)),
            ])
        }
        if effect == .notifyReady { postPrepareReadyNotification() }
    }

    private static func prepareOutcomeCode(_ outcome: PrepareTrip.Outcome) -> String {
        switch outcome {
        case .working: "working"
        case .needsDownload: "needsDownload"
        case .ready: "ready"
        case .failed: "failed"
        }
    }

    /// Only checks. Muesli asks for notification permission in the Action Button setup and nowhere else, and the
    /// prepare trip does not add a prompt: without it the user simply swipes back when they are ready.
    private func refreshNotificationPermission() {
        Task { @MainActor [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            self?.notificationsAllowedForPrepare = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
        }
    }

    private func postPrepareReadyNotification() {
        Task {
            let content = UNMutableNotificationContent()
            content.title = "Muesli is ready"
            content.body = "Switch back to your app and tap Record."
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "muesli.prepare.ready", content: content, trigger: nil)
            )
        }
    }

    /// Called before presenting a recording surface. Failed setup waits for an
    /// explicit retry; deleting a model must never silently download it again.
    func ensureModelReadyForRecording() {
        guard modelPreparation.phase == .idle else { return }
        prewarmModelIfNeeded(.recordingStart)
    }

    /// Loads the cleanup model when the user comes back to Muesli during a
    /// voice note, since it can't load while the app is in the background.
    func prewarmCleanupIfRecordingVoiceNote() {
        guard let activeSession, activeSession.kind == .quickDictation, activeSession.phase == .recording,
              !isKeyboardHandoffActive else { return }
        TranscriptCleaner.prewarm()
    }

    func prewarmModelIfNeeded(_ trigger: ModelPrewarmPolicy.Trigger) {
        guard !isRemovingTranscriptionModel else { return }
        #if DEBUG
        guard !Self.shouldSkipModelPrewarmForTesting() else { return }
        #endif
        guard hasCompletedOnboarding else { return }
        guard !isSelectedModelDownloadSuppressed else { return }
        guard modelPrewarmTask == nil else { return }
        guard modelPreparationTask == nil, !modelPreparation.isPreparing else { return }
        guard !isRecording, !hasMeetingRecordingInProgress else { return }

        let model = selectedTranscriptionModel
        let reason = trigger.rawValue
        switch prewarmDecision(for: trigger, loadInFlight: false) {
        case .skip(let skipReason):
            if skipReason == .backingOff {
                KeyboardDiagnosticsLog.record("model.prewarm.backingOff", ["trigger": reason, "model": model.rawValue])
            }
            return
        case .download:
            prepareSelectedModel(reason: "prewarm_\(reason)")
            return
        case .load:
            break
        }
        let coordinator = self
        modelPrewarmTask = Task { [engine, model] in
            do {
                try Task.checkCancellation()
                await engine.selectModel(model)
                let isLoaded = await engine.isLoaded(for: model)
                try Task.checkCancellation()
                guard coordinator.selectedTranscriptionModel == model else { return }
                guard !isLoaded else {
                    await MainActor.run {
                        guard coordinator.selectedTranscriptionModel == model else { return }
                        coordinator.modelPrewarmTask = nil
                        coordinator.modelPreparation = ModelPreparationState(
                            phase: .ready,
                            progress: 1,
                            status: "\(model.shortName) ready",
                            detail: "Loaded in memory"
                        )
                    }
                    return
                }

                // Foreground checks must not flash a loading state for a warm model.
                coordinator.modelPreparation = ModelPreparationState(
                    phase: .preparing,
                    progress: nil,
                    status: "Warming up the transcription engine...",
                    detail: model.shortName
                )
                AppTelemetry.signal(
                    "model_prewarm_started",
                    parameters: ["engine": model.engineIdentifier, "reason": reason]
                )
                // SuspendingClock stops while the app is suspended, so a load that straddles a backgrounding is not
                // mistaken for a slow one.
                let loadStart = SuspendingClock.now
                await MainActor.run { coordinator.loadWillStart(model) }
                try await engine.prepare { progress, status in
                    Task { @MainActor in
                        coordinator.applyModelPreparationProgress(progress, status: status, model: model)
                    }
                }
                let loadSeconds = (SuspendingClock.now - loadStart).totalSeconds

                await MainActor.run {
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.modelPrewarmTask = nil
                    coordinator.loadDidFinish(model, seconds: loadSeconds, userInitiated: false)
                    coordinator.modelPreparation = ModelPreparationState(
                        phase: .ready,
                        progress: 1,
                        status: "\(model.shortName) ready",
                        detail: "Loaded in memory"
                    )
                    AppTelemetry.signal(
                        "model_prewarm_completed",
                        parameters: ["engine": model.engineIdentifier, "reason": reason]
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    if coordinator.selectedTranscriptionModel == model {
                        coordinator.modelPrewarmTask = nil
                    }
                }
            } catch {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.modelPrewarmTask = nil
                    coordinator.modelPrewarmHistory.recordFailure(modelID: model.rawValue, now: Date(), stamp: coordinator.boot.stamp.loadKey)
                    coordinator.modelPreparation = ModelPreparationState(
                        phase: .failed,
                        progress: nil,
                        status: "Warmup paused",
                        detail: "Muesli will try again when you record"
                    )
                    AppTelemetry.failure(
                        "model_prewarm_failed",
                        domain: .model,
                        stage: "prewarm",
                        error: error,
                        reason: reason,
                        parameters: ["engine": model.engineIdentifier]
                    )
                }
            }
        }
    }

    func startOnboardingTestDictation() {
        guard !isOnboardingTestRecording, isTranscriptionModelReady else { return }
        MuesliHaptics.dictationStart()
        onboardingTestTranscript = ""
        onboardingTestError = nil
        isOnboardingTestTranscribing = false

        Task {
            do {
                recordCaptureLifecycle("startup.permissionRequested")
                try await recorder.requestPermission()
                recordCaptureLifecycle("startup.permissionResolved")
                try recorder.start()
                isOnboardingTestRecording = true
                startMetering { [weak self] level in
                    self?.onboardingTestInputLevel = level
                }
                AppTelemetry.signal("onboarding_test_started")
            } catch {
                onboardingTestError = error.localizedDescription
                stopMetering()
                AppTelemetry.failure(
                    "onboarding_test_failed",
                    domain: .audio,
                    stage: "recording",
                    error: error,
                    parameters: ["surface": "onboarding"]
                )
            }
        }
    }

    func stopOnboardingTestDictation() {
        guard isOnboardingTestRecording else { return }
        MuesliHaptics.dictationStop()
        isOnboardingTestRecording = false
        isOnboardingTestTranscribing = true
        stopMetering()
        onboardingTestError = nil

        Task {
            do {
                let audioURL = try recorder.stop()
                let outcome = try await runOfflineTranscriptionJob(
                    audioURL: audioURL
                ) { [weak self] in
                    guard let self else { return }
                    self.isOnboardingTestTranscribing = false
                    self.onboardingTestError = "Transcription stalled. Try again."
                    AppTelemetry.failure(
                        "onboarding_test_failed",
                        domain: .transcription,
                        stage: "transcription_timeout",
                        reason: "timeout",
                        isTimeout: true,
                        parameters: ["surface": "onboarding"]
                    )
                } operation: { [engine] progress in
                    try await engine.transcribe(audioURL: audioURL, progress: progress)
                }
                guard case .completed(let rawText) = outcome else { return }
                let text = postProcessTranscript(rawText)
                isOnboardingTestTranscribing = false
                onboardingTestError = nil
                if text.isEmpty {
                    onboardingTestError = "No speech detected. Try again."
                    AppTelemetry.signal("onboarding_test_empty", parameters: ["engine": engine.identifier])
                    return
                }
                onboardingTestTranscript = text
                AppTelemetry.signal(
                    "onboarding_test_completed",
                    parameters: ["engine": engine.identifier]
                )
            } catch {
                isOnboardingTestTranscribing = false
                onboardingTestError = error.localizedDescription
                AppTelemetry.failure(
                    "onboarding_test_failed",
                    domain: .transcription,
                    stage: "transcription",
                    error: error,
                    parameters: [
                        "engine": engine.identifier,
                        "surface": "onboarding"
                    ]
                )
            }
        }
    }

    func cancelOnboardingTestDictation() {
        guard isOnboardingTestRecording else { return }
        MuesliHaptics.dictationStop()
        isOnboardingTestRecording = false
        isOnboardingTestTranscribing = false
        onboardingTestInputLevel = 0
        onboardingTestError = nil
        stopMetering()
        recorder.cancel()
        AppTelemetry.signal("onboarding_test_cancelled")
    }

    func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: Self.onboardingCompletedKey)
        AppTelemetry.signal(
            "onboarding_completed",
            parameters: [
                "model_ready": modelPreparation.isReady ? "true" : "false",
                "use_case": selectedUseCase.rawValue
            ]
        )
        prewarmModelIfNeeded(.onboardingCompleted)
    }

    private func applyModelPreparationProgress(
        _ progress: Double,
        status: String?,
        model: LocalTranscriptionModel
    ) {
        guard selectedTranscriptionModel == model, modelPreparation.isPreparing else { return }
        let normalizedProgress = min(max(progress, 0), 1)
        let detail = status ?? "\(Int((normalizedProgress * 100).rounded()))% complete"
        let phase: ModelPreparationPhase = model.isDownloaded
            ? .preparing : ModelPreparationPolicy.phase(forProgressDetail: detail)

        modelPreparation = ModelPreparationState(
            phase: phase,
            progress: normalizedProgress,
            status: phase == .preparing
                ? "Optimizing for this \(DeviceKind.name)..."
                : "Downloading \(model.shortName)",
            detail: detail
        )
    }

    private func prepareDownloadedModelAfterBackgroundDownload(_ model: LocalTranscriptionModel) {
        guard selectedTranscriptionModel == model else { return }
        guard modelPreparationTask == nil else { return }

        modelPreparation = ModelPreparationState(
            phase: .preparing,
            progress: nil,
            status: "Optimizing for this \(DeviceKind.name)...",
            detail: "Download complete"
        )

        let coordinator = self
        modelPreparationTask = Task { [engine, model] in
            do {
                await engine.selectModel(model)
                let loadStart = SuspendingClock.now
                await MainActor.run { coordinator.loadWillStart(model) }
                try await engine.prepare { progress, status in
                    Task { @MainActor in
                        coordinator.applyModelPreparationProgress(progress, status: status, model: model)
                    }
                }
                let loadSeconds = (SuspendingClock.now - loadStart).totalSeconds

                await MainActor.run {
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.loadDidFinish(model, seconds: loadSeconds, userInitiated: true)
                    coordinator.finishModelPreparation(for: model)
                }
            } catch is CancellationError {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    if coordinator.selectedTranscriptionModel == model {
                        coordinator.modelPreparationTask = nil
                    }
                }
            } catch {
                await MainActor.run {
                    coordinator.loadDidEnd(model)
                    guard coordinator.selectedTranscriptionModel == model else { return }
                    coordinator.modelPreparationTask = nil
                    coordinator.modelPreparation = ModelPreparationState.failed(error)
                    AppTelemetry.failure(
                        "model_prepare_failed",
                        domain: .model,
                        stage: "prepare_after_download",
                        error: error,
                        parameters: ["engine": model.engineIdentifier]
                    )
                }
            }
        }
    }

    private func playOnboardingModelReadyCueIfNeeded(for model: LocalTranscriptionModel) {
        guard !hasCompletedOnboarding else { return }
        guard onboardingModelReadyCueModel != model else { return }
        onboardingModelReadyCueModel = model
        MuesliAudioCues.modelReady()
    }

    private func startCheckpointingDictationRecorder(
        audioURL: URL,
        sessionID: UUID,
        livePreview: LivePreviewEnginePolicy.Choice,
        usesDurableCheckpoints: Bool,
        validateStartup: () throws -> Void
    ) async throws {
        realtimeDictationCommittedText = ""
        liveDictationTranscript = ""
        clearKeyboardLiveTranscript()
        let previewPipe = await beginRealtimeDictationStream(livePreview)

        let chunksDirectory: URL
        if usesDurableCheckpoints {
            chunksDirectory = try await voiceNoteCheckpointStore.prepare(sessionID: sessionID, startedAt: .now)
        } else {
            chunksDirectory = try meetingChunkDirectory(for: sessionID)
            try? FileManager.default.removeItem(at: chunksDirectory)
            try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
        }

        let streamingRecorder = try await startStreamingCapture(
            chunksDirectory: chunksDirectory,
            audioURL: audioURL,
            routeStage: "realtime dictation",
            validateStartup: validateStartup
        ) { [weak self] recorder in
            recorder.onRecordingFailure = { [weak self] failure in
                Task { @MainActor in self?.handleVoiceNoteWriterFailure(failure) }
            }
            if let previewPipe {
                recorder.onAudioBuffer = { [previewPipe] buffer in previewPipe.append(buffer) }
            }
        }
        realtimeDictationRecorder = streamingRecorder
        realtimeDictationChunksDirectory = chunksDirectory
        isRealtimeDictationSessionActive = previewPipe != nil
    }

    /// Starts microphone capture for dictation and meetings alike. Both are
    /// started from a backgrounded Action Button intent, so they share the
    /// engine retry and wait until the microphone delivers samples.
    private func startStreamingCapture(
        chunksDirectory: URL,
        audioURL: URL,
        routeStage: String,
        validateStartup: () throws -> Void,
        configure: (StreamingMeetingRecorder) -> Void
    ) async throws -> StreamingMeetingRecorder {
        var startupAttempt = 0
        var candidate: StreamingMeetingRecorder?
        try await AudioEngineStartupRecovery.run(validate: validateStartup) {
            startupAttempt += 1
            KeyboardDiagnosticsLog.record("recording.engineAttempt", [
                "attempt": String(startupAttempt), "stage": routeStage
            ])
            let fresh = StreamingMeetingRecorder()
            candidate = fresh
            configure(fresh)
            // Retries happen only after a cleanup that kept the session active.
            try fresh.start(chunksDirectory: chunksDirectory, retainedAudioURL: audioURL,
                            routeStage: routeStage,
                            reusingActiveSession: startupAttempt > 1)
        } hasReceivedAudio: {
            candidate?.hasReceivedAudio == true
        } cleanup: { willRetry in
            candidate?.cancel(deactivatingSession: !willRetry)
            candidate = nil
        }
        guard let streamingRecorder = candidate else { throw CancellationError() }
        // Silence still produces buffers. Do not claim capture until it works.
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while !streamingRecorder.hasReceivedAudio {
                try Task.checkCancellation()
                try validateStartup()
                guard ContinuousClock.now < deadline else {
                    throw AudioRecorder.RecordingError.startFailed(stage: "microphone input readiness")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            try validateStartup()
        } catch {
            streamingRecorder.cancel()
            throw error
        }
        KeyboardDiagnosticsLog.record("recording.inputReady", ["stage": routeStage])
        return streamingRecorder
    }

    /// Starts streaming partials for the keyboard strip. The streaming session starts inside the processing task,
    /// so loading the preview model never delays the recording; buffers queue in the pipe meanwhile.
    private func beginRealtimeDictationStream(_ choice: LivePreviewEnginePolicy.Choice) async -> RealtimeAudioBufferPipe? {
        guard choice.streams else { return nil }
        if choice == .appleSpeech {
            return beginAppleSpeechLivePreviewStream()
        }
        let streamEngine: FluidAudioTranscriptionEngine
        if choice == .dedicated {
            streamEngine = livePreviewEngine
            await livePreviewEngine.selectModel(.parakeetRealtimeEou120m)
            livePreviewResidency.streamingStarted()
        } else {
            streamEngine = engine
            await engine.selectModel(selectedTranscriptionModel)
        }
        let pipe = RealtimeAudioBufferPipe()
        realtimeDictationBufferPipe = pipe
        realtimeDictationEngine = streamEngine
        realtimeDictationStreamIsFromFinalModel = choice == .finalModel
        let token = realtimeStreamGeneration.advance()
        let predecessor = lastRealtimeDictationTask
        let task = Task { [weak self, streamEngine, pipe] in
            _ = await predecessor?.value
            guard self?.isCurrentRealtimeStream(token) == true else { return false }
            do {
                try await streamEngine.startRealtimeSession(
                    partialTranscript: { [weak self] partial in
                        Task { @MainActor in self?.updateRealtimeDictationPartial(partial, token: token) }
                    },
                    endOfUtterance: { [weak self] utterance in
                        Task { @MainActor in self?.commitRealtimeDictationUtterance(utterance, token: token) }
                    }
                )
            } catch {
                if !(error is CancellationError) {
                    AppTelemetry.failure(
                        "realtime_dictation_start_failed",
                        domain: .transcription,
                        stage: "streaming_start",
                        error: error,
                        parameters: ["surface": "dictation", "engine": choice == .dedicated ? "preview" : "selected"]
                    )
                }
                // If the dedicated preview engine failed to start, fall back to on-device Apple Speech
                // so the user still gets live words while the selected model produces the final pass.
                if choice == .dedicated,
                   let self,
                   self.isCurrentRealtimeStream(token),
                   let fallback = self.startAppleSpeechFallback(token: token) {
                    self.isRealtimeDictationSessionReady = true
                    for await audioBuffer in pipe.stream {
                        guard self.isCurrentRealtimeStream(token) else { break }
                        fallback.append(audioBuffer.buffer)
                    }
                    return false
                }
                // Keep draining so queued audio is released; the final pass still runs on the full clip.
                for await _ in pipe.stream {}
                return false
            }
            guard self?.isCurrentRealtimeStream(token) == true else {
                // Abandoned while the model loaded: close the session we just opened before the next stream uses it.
                _ = try? await streamEngine.finishRealtimeSession()
                return false
            }
            self?.isRealtimeDictationSessionReady = true
            for await audioBuffer in pipe.stream {
                do {
                    try await streamEngine.processRealtimeAudioBuffer(audioBuffer.buffer)
                } catch is CancellationError {
                    break
                } catch {
                    AppTelemetry.failure(
                        "realtime_dictation_buffer_failed",
                        domain: .transcription,
                        stage: "streaming_buffer",
                        error: error,
                        parameters: ["surface": "dictation"]
                    )
                }
            }
            if self?.isCurrentRealtimeStream(token) != true {
                _ = try? await streamEngine.finishRealtimeSession()
                return false
            }
            return true
        }
        realtimeDictationProcessingTask = task
        lastRealtimeDictationTask = task
        return pipe
    }

    /// Streams live words with on-device Apple Speech when no Core ML streaming model is available.
    private func beginAppleSpeechLivePreviewStream() -> RealtimeAudioBufferPipe? {
        let token = realtimeStreamGeneration.advance()
        guard let session = startAppleSpeechFallback(token: token) else {
            realtimeStreamGeneration.invalidate()
            return nil
        }
        let pipe = RealtimeAudioBufferPipe()
        realtimeDictationBufferPipe = pipe
        realtimeDictationEngine = nil
        realtimeDictationStreamIsFromFinalModel = false
        isRealtimeDictationSessionReady = true
        let predecessor = lastRealtimeDictationTask
        let task = Task { [weak self, pipe, session] in
            _ = await predecessor?.value
            for await audioBuffer in pipe.stream {
                guard self?.isCurrentRealtimeStream(token) == true else { break }
                session.append(audioBuffer.buffer)
            }
            return true
        }
        realtimeDictationProcessingTask = task
        lastRealtimeDictationTask = task
        return pipe
    }

    private func startAppleSpeechFallback(token: Int) -> AppleSpeechLivePreviewSession? {
        appleSpeechLivePreview?.stop()
        let session = AppleSpeechLivePreviewSession()
        guard session.start(onPartial: { [weak self] text in
            self?.updateRealtimeDictationPartial(text, token: token)
        }) else {
            return nil
        }
        appleSpeechLivePreview = session
        return session
    }

    /// Ends the stream after the recorder stopped and returns what it heard (already post-processed).
    private func endRealtimeDictationStream() async throws -> (text: String, isFromFinalModel: Bool) {
        let isFromFinalModel = realtimeDictationStreamIsFromFinalModel
        if let applePreview = appleSpeechLivePreview {
            let pipe = realtimeDictationBufferPipe
            let task = realtimeDictationProcessingTask
            let streamEngine = realtimeDictationEngine
            pipe?.finish()
            if let task { _ = await BoundedWait.value(of: task, within: .milliseconds(250)) }
            let previewText = applePreview.finish()
            guard appleSpeechLivePreview === applePreview else {
                return ("", false)
            }
            resetRealtimeDictationStreamState()
            if let streamEngine { finishLivePreviewResidency(for: streamEngine) }
            let fallback = previewText.isEmpty ? liveDictationTranscript : previewText
            return (postProcessTranscript(fallback), false)
        }
        guard let pipe = realtimeDictationBufferPipe,
              let task = realtimeDictationProcessingTask,
              let streamEngine = realtimeDictationEngine
        else {
            resetRealtimeDictationStreamState()
            return ("", isFromFinalModel)
        }
        pipe.finish()
        let didStart: Bool
        if isFromFinalModel {
            didStart = await task.value
        } else {
            // The preview is optional: never wait on its model load, and only briefly on its queued audio.
            guard isRealtimeDictationSessionReady,
                  let drained = await BoundedWait.value(of: task, within: .seconds(1))
            else {
                abandonRealtimeDictationStream()
                return ("", isFromFinalModel)
            }
            didStart = drained
        }
        resetRealtimeDictationStreamState()
        defer { finishLivePreviewResidency(for: streamEngine) }
        guard didStart else { return ("", isFromFinalModel) }
        // The stream is a preview and a fallback; losing it must not cost the final pass.
        do {
            return (postProcessTranscript(try await streamEngine.finishRealtimeSession()), isFromFinalModel)
        } catch is CancellationError where Task.isCancelled {
            // Only the task's own cancellation stops the dictation. A backend that retired a failed live session
            // also throws CancellationError, and that recovers like any other stream failure.
            throw CancellationError()
        } catch {
            AppTelemetry.failure(
                "realtime_dictation_finish_failed",
                domain: .transcription,
                stage: "streaming_finish",
                error: error,
                parameters: ["surface": "dictation"]
            )
            // Best effort: the last partial can miss the tail that finish would have flushed.
            return (postProcessTranscript(liveDictationTranscript), isFromFinalModel)
        }
    }

    /// Cancel and startup-failure teardown: drop the stream without finishing it. The stream task closes its own
    /// engine session once it sees the stream is stale, and the next stream waits for it.
    private func abandonRealtimeDictationStream() {
        let streamEngine = realtimeDictationEngine
        realtimeDictationBufferPipe?.finish()
        realtimeDictationProcessingTask?.cancel()
        resetRealtimeDictationStreamState()
        if let streamEngine { finishLivePreviewResidency(for: streamEngine) }
    }

    private func isCurrentRealtimeStream(_ token: Int) -> Bool {
        realtimeStreamGeneration.isCurrent(token)
    }

    private func resetRealtimeDictationStreamState() {
        realtimeStreamGeneration.invalidate()
        isRealtimeDictationSessionReady = false
        appleSpeechLivePreview?.stop()
        appleSpeechLivePreview = nil
        realtimeDictationBufferPipe = nil
        realtimeDictationProcessingTask = nil
        realtimeDictationEngine = nil
        realtimeDictationStreamIsFromFinalModel = true
        isRealtimeDictationSessionActive = false
    }

    private func finishLivePreviewResidency(for streamEngine: FluidAudioTranscriptionEngine) {
        guard streamEngine === livePreviewEngine else { return }
        applyLivePreviewResidency(livePreviewResidency.streamingEnded())
    }

    private func handleLivePreviewMemoryWarning() {
        KeyboardDiagnosticsLog.record("livePreview.memoryWarning", ["loaded": String(livePreviewResidency.isLoaded)])
        applyLivePreviewResidency(livePreviewResidency.memoryWarning())
    }

    private func releaseDedicatedLivePreviewEngine() {
        applyLivePreviewResidency(livePreviewResidency.dedicatedEngineNotNeeded())
    }

    private func applyLivePreviewResidency(_ action: LivePreviewResidency.Action) {
        guard action == .unload else { return }
        Task { [livePreviewEngine] in await livePreviewEngine.unloadModel(.parakeetRealtimeEou120m) }
    }

    var livePreviewDownloadOffer: LivePreviewDownloadOffer {
        LivePreviewDownloadOffer.state(
            previewModelDownloaded: LocalTranscriptionModel.parakeetRealtimeEou120m.isDownloaded,
            selectedModelStreams: selectedTranscriptionModel.supportsRealtimeStreaming,
            previewDownloadProgress: livePreviewDownloadProgress,
            isPreviewDownloading: isLivePreviewModelDownloading,
            otherDownloadActive: modelPreparation.phase == .downloading
        )
    }

    func downloadLivePreviewModel() {
        guard case .available = livePreviewDownloadOffer else { return }
        isLivePreviewModelDownloading = true
        livePreviewDownloadProgress = nil
        Task { [weak self] in
            do {
                let startedInBackground = try await ModelBackgroundDownloadService.shared.startDownload(
                    for: .parakeetRealtimeEou120m
                )
                // false: already on disk (or finalized now), so the delegate will not call back.
                if !startedInBackground { self?.finishLivePreviewDownload() }
            } catch {
                self?.finishLivePreviewDownload()
                AppTelemetry.failure(
                    "live_preview_download_failed",
                    domain: .model,
                    stage: "start",
                    error: error,
                    parameters: ["engine": LocalTranscriptionModel.parakeetRealtimeEou120m.engineIdentifier]
                )
            }
        }
    }

    private func finishLivePreviewDownload() {
        isLivePreviewModelDownloading = false
        livePreviewDownloadProgress = nil
        publishKeyboardModelCatalog()
    }

    func cancelLivePreviewDownload() {
        guard isLivePreviewModelDownloading else { return }
        finishLivePreviewDownload()
        Task { await ModelBackgroundDownloadService.shared.cancelDownload(for: .parakeetRealtimeEou120m) }
        AppTelemetry.signal(
            "live_preview_download_cancelled",
            parameters: ["engine": LocalTranscriptionModel.parakeetRealtimeEou120m.engineIdentifier]
        )
    }

    private func updateRealtimeDictationPartial(_ partial: String, token: Int) {
        guard isCurrentRealtimeStream(token) else { return }
        let partial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !partial.isEmpty else { return }

        let committed = realtimeDictationCommittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if committed.isEmpty {
            liveDictationTranscript = partial
        } else {
            liveDictationTranscript = "\(committed) \(partial)"
        }
        saveKeyboardLiveTranscript(text: liveDictationTranscript, isFinal: false)
    }

    private func commitRealtimeDictationUtterance(_ utterance: String, token: Int) {
        guard isCurrentRealtimeStream(token) else { return }
        let utterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !utterance.isEmpty else { return }

        let committed = realtimeDictationCommittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if committed.isEmpty {
            realtimeDictationCommittedText = utterance
        } else if !committed.hasSuffix(utterance) {
            realtimeDictationCommittedText = "\(committed) \(utterance)"
        }
        liveDictationTranscript = realtimeDictationCommittedText
        saveKeyboardLiveTranscript(text: liveDictationTranscript, isFinal: false)
    }

    private func startRecording(
        for request: DictationRequest,
        source: String,
        startsAsNotepad: Bool = false,
        initialScratchpadText: String? = nil,
        requiresLiveActivity: Bool = false,
        completion: (@MainActor @Sendable (RecordingStartOutcome) -> Void)? = nil
    ) {
        let deliversToKeyboard = source == "keyboard" || ActionButtonCaptureSource.isActionButton(source)
        if deliversToKeyboard {
            do { try store.claimRequest(request) }
            catch {
                completion?(.failed(error.localizedDescription))
                return
            }
            transitionKeyboardSession(.handoffStarted(request.id))
        }
        let modelGate = RecordingModelGate.decide(
            isReady: isTranscriptionModelReady,
            isDownloaded: selectedTranscriptionModel.isDownloaded && !isSelectedModelDownloadSuppressed,
            isRemoving: isRemovingTranscriptionModel,
            modelName: selectedTranscriptionModel.shortName
        )
        if modelGate != .ready {
            KeyboardDiagnosticsLog.record("recording.modelNotReady", [
                "decision": modelGate.diagnosticsValue,
                "phase": String(describing: modelPreparation.phase),
                "source": source
            ])
        }
        // Load (or download) in the background, as before; a removed model stays removed.
        if modelGate != .ready, !isRemovingTranscriptionModel, !isSelectedModelDownloadSuppressed {
            prepareSelectedModel(reason: "\(source)_recording")
        }
        // Live text needs a loaded model; this recording is transcribed at stop instead.
        let streamsLiveText = modelGate == .ready && selectedTranscriptionModel.supportsRealtimeStreaming
        if case .refuse(let message) = modelGate {
            statusText = message
            if deliversToKeyboard {
                // Release only this failed startup's handoff, preserving any
                // unrelated recording or armed microphone session.
                if keyboardSessionState.phase == .handoff(request.id) {
                    transitionKeyboardSession(.requestFinished)
                }
                try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: message))
                saveKeyboardHandoff(requestID: request.id, phase: .failed, message: message)
                saveKeyboardRuntimeStatus(
                    isActive: canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .failed,
                    message: message,
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
            }
            completion?(.failed(message))
            return
        }
        guard !recordingStartupInProgress, !isRecording,
              !hasMeetingRecordingInProgress,
              !voiceNoteLifecycleState.isWorkActive,
              statusText != "Transcribing",
              !isRemovingTranscriptionModel
        else {
            if deliversToKeyboard {
                if refreshActiveKeyboardRequestIfNeeded(request) {
                    completion?(.failed("Muesli is already handling this request"))
                    return
                }

                let message = "Muesli is busy"
                if activeRequest?.id == request.id {
                    activeRequest = nil
                }
                try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: message))
                saveKeyboardHandoff(requestID: request.id, phase: .failed, message: message)
                saveKeyboardRuntimeStatus(
                    isActive: canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .failed,
                    message: message,
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
            }
            completion?(.failed("Muesli is busy"))
            return
        }
        // Notepad bursts never upload, so they never probe: a probe tells the server when the user is recording.
        if !startsAsNotepad {
            prewarmRemoteProcessing(startedFromKeyboard: isKeyboardHandoffActive, source: source)
        }
        // Opening the app no longer loads the model, so the load starts here and overlaps the speech.
        prewarmModelIfNeeded(.recordingStart)
        recordingStartupInProgress = true
        activeRequest = request
        let usesPersistentKeyboardSession = (source == "keyboard" && MuesliPreferences.keyboardSessionModeEnabled)
            || (deliversToKeyboard && isKeyboardSessionArmed)
        let micSessionID = usesPersistentKeyboardSession ? beginKeyboardMicSession() : nil
        setUsesPersistentKeyboardSession(usesPersistentKeyboardSession, for: request.id)
        liveDictationTranscript = ""
        realtimeDictationCommittedText = ""
        clearKeyboardLiveTranscript()
        let kind: RecordingSessionKind = deliversToKeyboard ? .keyboardDictation : .quickDictation
        let livePreviewChoice = LivePreviewEnginePolicy.choose(
            selectedModelStreams: selectedTranscriptionModel.supportsRealtimeStreaming,
            isKeyboardDictation: source == "keyboard",
            startsAsNotepad: startsAsNotepad,
            previewModelDownloaded: LocalTranscriptionModel.parakeetRealtimeEou120m.isDownloaded,
            appleSpeechAvailable: AppleSpeechLivePreviewSession.isAvailable
        )
        let longModeThreshold = startsAsNotepad
            ? VoiceNoteRecordingSchedule.checkpointIntervalSeconds
            : configuredLongVoiceNoteThreshold()
        var session = RecordingSession(
            requestID: request.id,
            kind: kind,
            keepsAudioRecording: startsAsNotepad
                ? false
                : MuesliPreferences.keepDictationAudioRecordingsEnabled,
            source: source,
            longFormThresholdSeconds: longModeThreshold,
            scratchpadText: initialScratchpadText
        )
        if deliversToKeyboard {
            saveKeyboardHandoff(
                requestID: request.id,
                phase: .startAcknowledged,
                message: "Starting"
            )
        }

        let startupGeneration = keyboardMicSession.generation
        let validateStartup: () throws -> Void = { [self] in
            try Task.checkCancellation()
            guard activeRequest?.id == request.id,
                  keyboardMicSession.generation == startupGeneration else { throw CancellationError() }
            if deliversToKeyboard {
                let handoff = try store.keyboardHandoffState()
                guard handoff.permitsCaptureStartup(for: request.id) else { throw CancellationError() }
            }
        }
        Task {
            await KeyboardDiagnosticsLog.$captureRequestID.withValue(request.id.uuidString) {
                defer {
                    recordCaptureLifecycle("startup.exited")
                    recordingStartupInProgress = false
                }
                let startupTime = Date()
                KeyboardDiagnosticsLog.record("recording.startRequested", [
                    "request": request.id.uuidString,
                    "source": source,
                    "app_state": String(UIApplication.shared.applicationState.rawValue),
                    "persistent": String(usesPersistentKeyboardSession)
                ])
                var didStartRequiredLiveActivity = false
                do {
                    let audioURL = try store.newDictationAudioFileURL(startedAt: session.createdAt)
                    session.audioFileName = audioURL.lastPathComponent
                    session.startedAt = .now
                    try store.saveSession(session)
                    recordCaptureLifecycle("startup.permissionRequested")
                    try await recorder.requestPermission()
                    recordCaptureLifecycle("startup.permissionResolved")
                    try await ActionButtonCaptureStartup.run(validateOwnership: validateStartup) {
                        if !usesPersistentKeyboardSession, keyboardSessionKeeper.isRunning {
                            keyboardSessionKeeper.stop(deactivateSession: true)
                            if let sessionID = keyboardMicSession.id {
                                keyboardMicActivity.update(sessionID: sessionID, isRecording: false, isReady: false)
                            }
                            transitionKeyboardSession(.requestFinished)
                            try? store.clearKeyboardRuntimeStatus()
                        }
                        try validateStartup()
                        if usesPersistentKeyboardSession {
                            if !keyboardSessionKeeper.canAcceptStartCommand {
                                if !keyboardSessionKeeper.isRunning {
                                    try await keyboardSessionKeeper.start()
                                }
                                guard await keyboardSessionKeeper.waitUntilCanAcceptStartCommand() else {
                                    throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session input")
                                }
                            }
                            guard let micSessionID, keyboardMicSession.owns(micSessionID),
                                  !Task.isCancelled else {
                                keyboardSessionKeeper.stop(deactivateSession: !hasMeetingRecordingInProgress)
                                throw CancellationError()
                            }
                            transitionKeyboardSession(.startSucceeded)
                            let checkpointDirectory: URL?
                            if longModeThreshold != nil {
                                checkpointDirectory = try await voiceNoteCheckpointStore.prepare(
                                    sessionID: session.id,
                                    startedAt: session.startedAt ?? session.createdAt
                                )
                            } else {
                                checkpointDirectory = nil
                            }
                            let previewPipe = await beginRealtimeDictationStream(livePreviewChoice)
                            var previewFeed: (@Sendable (AVAudioPCMBuffer) -> Void)?
                            if let previewPipe {
                                previewFeed = { buffer in previewPipe.append(buffer) }
                            }
                            try validateStartup()
                            guard keyboardMicSession.owns(micSessionID), !Task.isCancelled else { throw CancellationError() }
                            try keyboardSessionKeeper.beginSegment(
                                outputURL: audioURL,
                                checkpointDirectory: checkpointDirectory,
                                onAudioBuffer: previewFeed
                            )
                            isRealtimeDictationSessionActive = previewPipe != nil
                            transitionKeyboardSession(.recordingStarted(request.id))
                        } else if livePreviewChoice.streams || longModeThreshold != nil {
                            try await startCheckpointingDictationRecorder(
                                audioURL: audioURL,
                                sessionID: session.id,
                                livePreview: livePreviewChoice,
                                usesDurableCheckpoints: longModeThreshold != nil,
                                validateStartup: validateStartup
                            )
                        } else {
                            try recorder.start(
                                outputURL: audioURL
                            )
                        }
                    } publishActivity: {
                        if requiresLiveActivity {
                            didStartRequiredLiveActivity = await liveActivityController.start(
                                session: session,
                                requestID: request.id,
                                phase: "Listening",
                                detail: ""
                            )
                            guard didStartRequiredLiveActivity else {
                                throw ActionButtonCaptureFailure.liveActivityUnavailable
                            }
                        }
                    } cancelAudio: {
                        if usesPersistentKeyboardSession {
                            keyboardSessionKeeper.cancelSegment()
                        } else {
                            cleanupRealtimeDictationRecorder()
                            recorder.cancel()
                        }
                    }
                    if source == "keyboard", let micSessionID, keyboardMicSession.owns(micSessionID) {
                        keyboardMicActivity.start(sessionID: micSessionID, isRecording: true)
                    }
                    refreshAudioInputRoute()
                    activeSession = session
                    isRecording = true
                    guard beginVoiceNoteLifecycle(
                        sessionID: session.id,
                        requestID: request.id,
                        threshold: longModeThreshold
                    ) else {
                        throw VoiceNoteCaptureFailure.invalidLifecycleTransition
                    }
                    if startsAsNotepad {
                        guard let promotedSession = promoteActiveVoiceNoteToLongForm(sessionID: session.id) else {
                            throw VoiceNoteCaptureFailure.invalidLifecycleTransition
                        }
                        session = promotedSession
                    }
                    if deliversToKeyboard, !usesPersistentKeyboardSession {
                        transitionKeyboardSession(.recordingStarted(request.id))
                    }
                    startRecordingTimer(startedAt: session.startedAt ?? .now)
                    if deliversToKeyboard {
                        saveKeyboardHandoff(
                            requestID: request.id,
                            phase: .recordingStarted,
                            message: "Listening"
                        )
                        saveKeyboardRuntimeStatus(
                            isActive: true,
                            activeRequestID: request.id,
                            phase: .recording,
                            message: "Listening",
                            supportsBackgroundStart: canStartKeyboardRequestsInBackground
                        )
                    }
                    startMetering { [weak self] level in
                        guard let self else { return }
                        self.inputLevel = level
                        self.publishLiveActivityWaveform(level, sessionID: session.id)
                        if deliversToKeyboard {
                            self.publishKeyboardRuntimeLevel(level, requestID: request.id)
                        }
                    }
                    statusText = "Recording"
                    if !deliversToKeyboard { TranscriptCleaner.prewarm() }
                    AppTelemetry.signal("dictation_started", parameters: ["source": source])
                    try store.saveStatus(.init(requestID: request.id, phase: .recording))
                    if deliversToKeyboard {
                        await processPendingKeyboardCommand()
                    }
                    // A keyboard recording on the persistent mic session never gets a voice note card: it is the keyboard mic
                    // card's job, and that card is off unless the user turned it on.
                    if !requiresLiveActivity, !(source == "keyboard" && micSessionID != nil) {
                        Task {
                            await liveActivityController.start(
                                session: session,
                                requestID: request.id,
                                phase: startsAsNotepad ? "Notepad" : "Listening",
                                detail: startsAsNotepad ? "Securing audio locally" : "Recording voice note"
                            )
                        }
                    }
                    KeyboardDiagnosticsLog.record("recording.started", [
                        "request": request.id.uuidString,
                        "elapsed_ms": String(Int(Date().timeIntervalSince(startupTime) * 1_000))
                    ])
                    completion?(.started)
                } catch {
                    KeyboardDiagnosticsLog.record("recording.startFailed", [
                        "request": request.id.uuidString,
                        "elapsed_ms": String(Int(Date().timeIntervalSince(startupTime) * 1_000))
                    ])
                    if didStartRequiredLiveActivity {
                        await liveActivityController.end(
                            phase: "Failed",
                            detail: error.localizedDescription,
                            session: session,
                            dismissal: .immediate
                        )
                    }
                    session.phase = error is CancellationError ? .cancelled : .failed
                    session.errorMessage = error.localizedDescription
                    cleanupNonRetainedAudio(for: &session)
                    try? store.saveSession(session)
                    cleanupRealtimeDictationRecorder()
                    if session.longFormThresholdSeconds != nil {
                        try? await voiceNoteCheckpointStore.delete(sessionID: session.id)
                    }
                    finishVoiceNoteLifecycle(sessionID: session.id)
                    activeSession = nil
                    activeRequest = nil
                    stopRecordingTimer()
                    statusText = error.localizedDescription
                    clearKeyboardLiveTranscript()
                    clearPersistentKeyboardSessionRoute(for: request.id)
                    stopMetering()
                    if usesPersistentKeyboardSession {
                        keyboardSessionKeeper.cancelSegment()
                    }
                    transitionKeyboardSession(.requestFinished)
                    resumeKeyboardSessionKeeperIfNeeded()
                    AppTelemetry.failure(
                        "dictation_failed",
                        domain: .audio,
                        stage: "recording",
                        error: error,
                        parameters: ["source": source]
                    )
                    try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: error.localizedDescription))
                    if deliversToKeyboard {
                        if let command = try? store.pendingCommand(), command.requestID == request.id {
                            try? store.clearPendingCommand(matching: request.id)
                        }
                        saveKeyboardHandoff(
                            requestID: request.id,
                            phase: error is CancellationError ? .cancelled : .failed,
                            message: error.localizedDescription
                        )
                    }
                    completion?(.failed(error.localizedDescription))
                }
            }
        }
    }

    private func stopRecording() {
        guard let request = activeRequest else { return }
        stopRecording(requestID: request.id)
    }

    private func recoverKeyboardTranscription(
        request: DictationRequest,
        session: RecordingSession,
        audioURL: URL,
        lifecycleRunnerID: UUID
    ) {
        let backgroundTaskID = beginTranscriptionBackgroundTask()
        let task = Task {
            let trace = DictationExitTrace(requestID: request.id) { KeyboardDiagnosticsLog.record($0) }
            trace.reach(.transcribing)
            let transcriptionStartedAt = ContinuousClock.now
            defer {
                endTranscriptionBackgroundTask(matching: backgroundTaskID)
                trace.closeIfOpen()
            }

            do {
                await engine.selectModel(selectedTranscriptionModel)
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: session.id,
                    requestID: request.id,
                    runnerID: lifecycleRunnerID
                ) else {
                    finishLifecycleLost(trace)
                    return
                }
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.transcriptionStarted(
                    request: request.id, model: engine.identifier, audioMs: nil
                ))
                saveKeyboardHandoff(
                    requestID: request.id,
                    phase: .transcribingStarted,
                    message: "Recovering transcription"
                )
                let outcome = try await runOfflineTranscriptionJob(
                    audioURL: audioURL,
                    onProgress: { [weak self] update in
                        guard let self,
                              self.isCurrentVoiceNoteLifecycle(
                                  sessionID: session.id,
                                  requestID: request.id,
                                  runnerID: lifecycleRunnerID
                              )
                        else { return }
                        let message = self.transcriptionStatusMessage(for: update)
                        self.statusText = "Transcribing"
                        try? self.store.saveStatus(.init(requestID: request.id, phase: .transcribing, message: message))
                        self.saveKeyboardHandoff(requestID: request.id, phase: .transcribingStarted, message: message)
                        self.saveKeyboardRuntimeStatus(
                            isActive: true,
                            activeRequestID: request.id,
                            phase: .transcribing,
                            message: message,
                            supportsBackgroundStart: self.canStartKeyboardRequestsInBackground
                        )
                    },
                    onTimeout: {}
                ) { [engine] progress in
                    try await engine.transcribe(audioURL: audioURL, progress: progress)
                }
                guard case .completed(let rawText) = outcome else {
                    throw VoiceNoteRetryError.timeout
                }
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: session.id,
                    requestID: request.id,
                    runnerID: lifecycleRunnerID
                ) else {
                    finishLifecycleLost(trace)
                    return
                }
                let text = postProcessTranscript(rawText)
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.transcriptionFinished(
                    request: request.id,
                    model: engine.identifier,
                    durationMs: Self.milliseconds(since: transcriptionStartedAt),
                    source: .onDevice,
                    characters: text.count
                ))
                let delivery = try await finalDeliveryText(for: request, transcript: text)
                trace.reach(.persisting)
                let savedTranscript = Transcript(
                    sessionID: session.id,
                    text: text,
                    engineIdentifier: engine.identifier
                )
                try store.saveTranscript(savedTranscript)
                cacheTranscript(savedTranscript)

                var completedSession = session
                completedSession.phase = .completed
                completedSession.endedAt = completedSession.endedAt ?? .now
                completedSession.transcriptID = savedTranscript.id
                completedSession.engineIdentifier = engine.identifier
                completedSession.errorMessage = nil
                completedSession.protectedAudioUntilTranscriptCompletes = false
                completedSession.hasDurableAudioCheckpoint = false
                completedSession.lastTranscriptionFailureReason = nil
                cleanupNonRetainedAudio(for: &completedSession)
                try store.saveSession(completedSession)
                if completedSession.longFormThresholdSeconds != nil {
                    try? await voiceNoteCheckpointStore.delete(sessionID: completedSession.id)
                }
                finishVoiceNoteLifecycle(sessionID: completedSession.id)
                exportRetainedAudioIfNeeded(for: completedSession)

                let existingResult = try? store.result(for: request.id)
                let result = DictationResult(
                    id: existingResult?.id ?? UUID(),
                    requestID: request.id,
                    sessionID: savedTranscript.sessionID,
                    text: delivery.text,
                    createdAt: completedSession.createdAt,
                    engineIdentifier: engine.identifier,
                    source: completedSession.source,
                    rewrite: delivery.rewrite
                )
                try store.saveResult(result)
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.resultPersisted(
                    request: request.id, historyID: completedSession.id, characters: delivery.text.count
                ))
                scheduleICloudSyncAfterLocalChange(reason: "dictation_completed")
                trace.reach(.delivering)
                deliverKeyboardTranscript(delivery.text, requestID: request.id)
                try store.clearPendingRequest(matching: request.id)
                trace.reach(.completed)
                trace.finish(.saved)
                activeRequest = nil
                activeSession = nil
                transitionKeyboardSession(.requestFinished)
                statusText = "Ready"
                requestHistoryRefresh()
                saveKeyboardRuntimeStatus(
                    isActive: canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .idle,
                    message: isKeyboardSessionArmed ? "Keyboard session ready" : "Ready",
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
                resumeKeyboardSessionKeeperIfNeeded()
                keyboardMicActivity.showCompletion(sessionID: keyboardMicSession.id)
                AppTelemetry.signal(
                    "keyboard_transcription_recovered",
                    parameters: [
                        "engine": engine.identifier,
                        "empty": text.isEmpty ? "true" : "false"
                    ]
                )
            } catch {
                guard isCurrentVoiceNoteLifecycle(
                    sessionID: session.id,
                    requestID: request.id,
                    runnerID: lifecycleRunnerID
                ) else {
                    finishLifecycleLost(trace)
                    return
                }
                let failureReason = voiceNoteFailureReason(for: error)
                finishFailedDictation(trace, error: error, failure: failureReason, startedAt: transcriptionStartedAt)
                _ = await persistVoiceNoteFailure(
                    session,
                    reason: failureReason,
                    message: error.localizedDescription
                )
                try? store.saveStatus(.init(
                    requestID: request.id,
                    phase: .failed,
                    message: error.localizedDescription
                ))
                saveKeyboardHandoff(
                    requestID: request.id,
                    phase: .failed,
                    message: error.localizedDescription
                )
                activeRequest = nil
                activeSession = nil
                try? store.clearPendingRequest(matching: request.id)
                try? store.clearPendingCommand(matching: request.id)
                transitionKeyboardSession(.requestFinished)
                statusText = error.localizedDescription
                saveKeyboardRuntimeStatus(
                    isActive: canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .failed,
                    message: error.localizedDescription,
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
                resumeKeyboardSessionKeeperIfNeeded()
                AppTelemetry.failure(
                    "keyboard_transcription_recovery_failed",
                    domain: .transcription,
                    stage: VoiceNoteFailureTelemetryPolicy.stage(
                        for: failureReason,
                        standard: "keyboard_recovery",
                        timeout: "keyboard_recovery_timeout"
                    ),
                    error: error,
                    reason: failureReason.rawValue,
                    isTimeout: failureReason == .timeout,
                    parameters: ["engine": engine.identifier]
                )
            }
        }
        voiceNoteLifecycleRunner?.transcriptionTask = task
    }

    private func stopRecording(requestID: UUID) {
        KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopReceived(
            request: requestID, source: isKeyboardHandoffActive ? "keyboard" : "app"
        ))
        guard !rejectConflictingKeyboardCommand(requestID: requestID, action: .stop) else {
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopIgnored(request: requestID, reason: .conflictingCommand))
            return
        }

        // A Stop delivered after relaunch has no live recorder to stop. Resolve
        // persisted work before adopting its ID; otherwise adoption itself makes
        // recoverKeyboardRequestIfNeeded reject the interrupted recording.
        if !isRecording && !recordingStartupInProgress {
            let request = (try? store.pendingRequest()).flatMap { $0.id == requestID ? $0 : nil }
                ?? DictationRequest(id: requestID)
            if refreshActiveKeyboardRequestIfNeeded(request) || recoverKeyboardRequestIfNeeded(request) {
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopIgnored(request: requestID, reason: .recoveredFromStorage))
                return
            }
            let message = "Recording was interrupted. Start a new dictation."
            try? store.saveStatus(.init(requestID: requestID, phase: .failed, message: message))
            saveKeyboardHandoff(requestID: requestID, phase: .failed, message: message)
            try? store.clearPendingRequest(matching: requestID)
            statusText = message
            KeyboardDiagnosticsLog.record("recording.interruptedStop", ["outcome": "noRecoverableRecording"])
            return
        }

        let request: DictationRequest
        var session = activeSession
        if let activeRequest, activeRequest.id == requestID {
            request = activeRequest
        } else if let pendingRequest = try? store.pendingRequest(), pendingRequest.id == requestID {
            request = pendingRequest
            activeRequest = pendingRequest
            session = try? store.recordingSession(requestID: requestID)
        } else {
            let message = "No active recording found. Start a new voice note."
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopIgnored(request: requestID, reason: .noActiveRequest))
            statusText = message
            try? store.saveStatus(.init(requestID: requestID, phase: .failed, message: message))
            saveKeyboardHandoff(requestID: requestID, phase: .failed, message: message)
            return
        }

        guard isRecording else {
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopIgnored(request: requestID, reason: .notRecording))
            return
        }

        if let thresholdSession = session,
           !thresholdSession.isLongForm,
           let threshold = thresholdSession.longFormThresholdSeconds,
           currentRecordingElapsedTime() >= Double(threshold),
           let promotedSession = promoteActiveVoiceNoteToLongForm(sessionID: thresholdSession.id) {
            session = promotedSession
        }

        let usesPersistentKeyboardSession = usesPersistentKeyboardSession(for: request.id)
        let lifecycleRunnerID: UUID?
        if let session {
            guard let runner = voiceNoteLifecycleRunner,
                  runner.sessionID == session.id,
                  runner.requestID == request.id,
                  transitionVoiceNoteLifecycle(.stopRequested(session.id))
            else {
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.stopIgnored(request: requestID, reason: .lifecycleRejected))
                return
            }
            lifecycleRunnerID = runner.id
            stopVoiceNoteRecordingTasks(sessionID: session.id)
            if session.isLongForm {
                AppTelemetry.contextualSignal(
                    "long_voice_note_stop_requested",
                    parameters: voiceNoteTelemetryParameters(
                        session: session,
                        checkpointCount: longVoiceNoteCheckpointCount
                    )
                )
            }
        } else {
            lifecycleRunnerID = nil
        }
        let elapsedAtStop = currentRecordingElapsedTime()
        isRecording = false
        stopMetering()
        stopRecordingTimer()
        statusText = "Saving audio"
        if isKeyboardHandoffActive {
            transitionKeyboardSession(.transcribing(request.id))
        }
        try? store.saveStatus(.init(requestID: request.id, phase: .transcribing, message: "Transcribing"))
        if isKeyboardHandoffActive {
            saveKeyboardHandoff(
                requestID: request.id,
                phase: .stopAcknowledged,
                message: "Finalizing audio"
            )
            saveKeyboardRuntimeStatus(
                isActive: true,
                activeRequestID: request.id,
                phase: .transcribing,
                message: "Transcribing",
                supportsBackgroundStart: canStartKeyboardRequestsInBackground
            )
        }
        if var session {
            session.phase = .transcriptionQueued
            session.endedAt = .now
            try? store.saveSession(session)
            activeSession = session
            Task {
                await liveActivityController.update(
                    phase: "Transcribing",
                    detail: "Preparing text for the keyboard",
                    session: session
                )
            }
        }

        let startedFromKeyboard = isKeyboardHandoffActive
        let finishedKeyboardSegment: Result<KeyboardSessionKeeper.SegmentResult, Error>? = usesPersistentKeyboardSession
            ? Result { try keyboardSessionKeeper.finishSegment() } : nil
        let backgroundTaskID = beginTranscriptionBackgroundTask()
        let transcriptionTask = Task {
            // One `dictation.exit` event per request, whichever way this task leaves: see DictationExitTrace.
            let trace = DictationExitTrace(requestID: request.id) { KeyboardDiagnosticsLog.record($0) }
            trace.reach(.stopping)
            var transcriptionStartedAt: ContinuousClock.Instant?
            defer {
                endTranscriptionBackgroundTask(matching: backgroundTaskID)
                trace.closeIfOpen()
            }

            do {
                trace.reach(.finalizingAudio)
                let usesCheckpointingRecorder = realtimeDictationRecorder != nil
                let audioURL: URL
                var finalCheckpoint: MeetingAudioChunk?
                var finalWriterFailure: CheckpointingAudioWriterFailure?
                var realtimeText = ""

                if usesPersistentKeyboardSession {
                    guard let finishedKeyboardSegment else { throw AudioRecorder.RecordingError.noRecording }
                    let segment = try finishedKeyboardSegment.get()
                    audioURL = segment.audioURL
                    finalCheckpoint = segment.finalCheckpoint
                    finalWriterFailure = segment.writerFailure
                } else if usesCheckpointingRecorder {
                    let stoppedAudio = realtimeDictationRecorder?.stop()
                    realtimeDictationRecorder = nil
                    finalCheckpoint = stoppedAudio?.finalChunk
                    finalWriterFailure = stoppedAudio?.writerFailure
                    guard let retainedAudioURL = stoppedAudio?.retainedAudioURL else {
                        throw AudioRecorder.RecordingError.noRecording
                    }
                    audioURL = retainedAudioURL
                } else {
                    audioURL = try recorder.stop()
                }
                let audioFacts = AudioFileFacts.read(audioURL)
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.recordingStopped(
                    request: request.id,
                    durationMs: Int(elapsedAtStop * 1_000),
                    samples: audioFacts?.frames ?? 0,
                    bytes: audioFacts?.bytes ?? 0,
                    fileWritten: audioFacts != nil
                ))
                // Both recorders have stopped feeding the pipe; finish whichever engine streamed.
                let stream = try await endRealtimeDictationStream()
                realtimeText = stream.text

                if let currentSession = activeSession ?? session,
                   currentSession.longFormThresholdSeconds != nil {
                    let manifest = try await voiceNoteCheckpointStore.finalize(
                        sessionID: currentSession.id,
                        finalCheckpoint: finalCheckpoint
                    )
                    guard let lifecycleRunnerID,
                          isCurrentVoiceNoteLifecycle(
                              sessionID: currentSession.id,
                              requestID: request.id,
                              runnerID: lifecycleRunnerID
                          )
                    else {
                        finishLifecycleLost(trace)
                        return
                    }
                    longVoiceNoteCheckpointCount = manifest.entries.count
                    let checkpointFinalizationFailed = finalWriterFailure == .checkpointWrite
                        || finalWriterFailure == .checkpointRotation
                    longVoiceNoteAudioIsSecured = !manifest.entries.isEmpty
                        && !checkpointFinalizationFailed
                    var finalizedSession = activeSession ?? currentSession
                    finalizedSession.hasDurableAudioCheckpoint = longVoiceNoteAudioIsSecured
                    if finalizedSession.isLongForm {
                        finalizedSession.protectedAudioUntilTranscriptCompletes =
                            longVoiceNoteAudioIsSecured
                    }
                    activeSession = finalizedSession
                    try? store.saveSession(finalizedSession)
                    guard transitionVoiceNoteLifecycle(.audioFinalized(currentSession.id)),
                          transitionVoiceNoteLifecycle(.transcriptionQueued(currentSession.id))
                    else {
                        throw VoiceNoteCaptureFailure.invalidLifecycleTransition
                    }
                    if currentSession.isLongForm, !manifest.entries.isEmpty {
                        var checkpointParameters = voiceNoteTelemetryParameters(
                            session: currentSession,
                            checkpointCount: manifest.entries.count
                        )
                        checkpointParameters["checkpoint_kind"] = "final"
                        AppTelemetry.contextualSignal(
                            "long_voice_note_audio_checkpoint_saved",
                            parameters: checkpointParameters
                        )
                    }
                    if currentSession.isLongForm {
                        guard longVoiceNoteAudioIsSecured else {
                            throw VoiceNoteCaptureFailure.missingDurableCheckpoint
                        }
                        AppTelemetry.contextualSignal(
                            "long_voice_note_transcription_queued",
                            parameters: voiceNoteTelemetryParameters(
                                session: currentSession,
                                checkpointCount: manifest.entries.count
                            )
                        )
                    }
                }
                if let finalWriterFailure {
                    throw VoiceNoteCaptureFailure.writer(finalWriterFailure)
                }
                if var currentSession = activeSession ?? session {
                    guard let lifecycleRunnerID,
                          isCurrentVoiceNoteLifecycle(
                              sessionID: currentSession.id,
                              requestID: request.id,
                              runnerID: lifecycleRunnerID
                          )
                    else {
                        finishLifecycleLost(trace)
                        return
                    }
                    currentSession.phase = .transcribing
                    currentSession.lastTranscriptionAttemptAt = .now
                    activeSession = currentSession
                    try? store.saveSession(currentSession)
                    guard transitionVoiceNoteLifecycle(.transcriptionStarted(currentSession.id)) else {
                        throw VoiceNoteCaptureFailure.invalidLifecycleTransition
                    }
                }
                statusText = "Transcribing"
                trace.reach(.transcribing)
                transcriptionStartedAt = ContinuousClock.now
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.transcriptionStarted(
                    request: request.id, model: engine.identifier, audioMs: audioFacts?.durationMs
                ))
                if startedFromKeyboard {
                    saveKeyboardHandoff(
                        requestID: request.id,
                        phase: .transcribingStarted,
                        message: "Transcribing"
                    )
                }

                // Two passes: the streaming text was only a preview. The full-clip pass (on-device beside the
                // remote endpoint) is inserted; the stream is the fallback when that pass fails or comes back empty.
                let decision = try await FinalTextPolicy.resolve(
                    streamingText: realtimeText,
                    isLongForm: (activeSession ?? session)?.isLongForm == true,
                    streamingIsFromFinalModel: stream.isFromFinalModel,
                    timeoutError: VoiceNoteRetryError.timeout
                ) {
                    // With streaming text to fall back to, the policy swallows this pass's failure; record why here.
                    let fallsBackToStream = !realtimeText.isEmpty
                    let outcome: OfflineTranscriptionJobOutcome<RemoteTranscriptionOrchestrator.Outcome>
                    do {
                        outcome = try await self.runKeyboardTranscriptionJob(
                            audioURL: audioURL,
                            request: request,
                            startedFromKeyboard: startedFromKeyboard,
                            source: (self.activeSession ?? session)?.source
                        )
                    } catch {
                        if fallsBackToStream, !(error is CancellationError) {
                            AppTelemetry.failure(
                                "dictation_final_pass_failed",
                                domain: .transcription,
                                stage: "final_pass",
                                error: error,
                                parameters: ["engine": self.engine.identifier, "fallback": "streaming"]
                            )
                        }
                        throw error
                    }
                    guard case .completed(let transcription) = outcome else {
                        if fallsBackToStream {
                            AppTelemetry.failure(
                                "dictation_final_pass_failed",
                                domain: .transcription,
                                stage: "final_pass_timeout",
                                error: VoiceNoteRetryError.timeout,
                                isTimeout: true,
                                parameters: ["engine": self.engine.identifier, "fallback": "streaming"]
                            )
                        }
                        return nil
                    }
                    return FinalTextPolicy.FinalPass(
                        text: self.postProcessTranscript(transcription.text),
                        isRemote: transcription.source == .remote
                    )
                }
                let transcribedText = decision.text
                let textSource: TextSource = switch decision.source {
                case .streaming: .streaming
                case .finalPass(let isRemote): isRemote ? .remote : .onDevice
                }
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.transcriptionFinished(
                    request: request.id,
                    model: engine.identifier,
                    durationMs: Self.milliseconds(since: transcriptionStartedAt),
                    source: textSource,
                    characters: transcribedText.count
                ))
                let transcriptEngineIdentifier = decision.source == .finalPass(isRemote: true)
                    ? RemoteTranscriptionService.engineIdentifier
                    : engine.identifier
                if decision.source == .streaming {
                    KeyboardDiagnosticsLog.record("dictation.finalText", ["source": "streaming"])
                }
                let text = await cleanUpTranscript(transcribedText, fromKeyboard: startedFromKeyboard)
                if let currentSession = activeSession ?? session {
                    guard let lifecycleRunnerID,
                          isCurrentVoiceNoteLifecycle(
                              sessionID: currentSession.id,
                              requestID: request.id,
                              runnerID: lifecycleRunnerID
                          )
                    else {
                        finishLifecycleLost(trace)
                        return
                    }
                }
                liveDictationTranscript = text
                guard !isRecordingSessionCancelled(requestID: request.id) else {
                    trace.finish(.cancelled, detail: cancelDetail(for: request.id))
                    if startedFromKeyboard {
                        saveKeyboardHandoff(requestID: request.id, phase: .cancelled, message: "Cancelled")
                        saveKeyboardRuntimeStatus(
                            isActive: canStartKeyboardRequestsInBackground,
                            activeRequestID: nil,
                            phase: .idle,
                            message: isKeyboardSessionArmed ? "Keyboard session ready" : "Ready",
                            supportsBackgroundStart: canStartKeyboardRequestsInBackground
                        )
                    }
                    clearPersistentKeyboardSessionRoute(for: request.id)
                    try? store.clearPendingRequest(matching: request.id)
                    try? store.saveStatus(.idle)
                    return
                }
                if isKeyboardSessionArmed {
                    transitionKeyboardSession(.transcribing(request.id))
                }
                let delivery = try await finalDeliveryText(for: request, transcript: text)
                trace.reach(.persisting)
                let completedSession = activeSession ?? session
                let transcript: Transcript?
                let resultCreatedAt: Date
                if var completedSession {
                    resultCreatedAt = completedSession.createdAt
                    let savedTranscript = Transcript(
                        sessionID: completedSession.id,
                        text: text,
                        engineIdentifier: transcriptEngineIdentifier
                    )
                    try store.saveTranscript(savedTranscript)
                    cacheTranscript(savedTranscript)
                    completedSession.phase = .completed
                    completedSession.audioFileName = completedSession.audioFileName ?? audioURL.lastPathComponent
                    completedSession.transcriptID = savedTranscript.id
                    completedSession.engineIdentifier = transcriptEngineIdentifier
                    completedSession.errorMessage = nil
                    completedSession.protectedAudioUntilTranscriptCompletes = false
                    completedSession.hasDurableAudioCheckpoint = false
                    completedSession.lastTranscriptionFailureReason = nil
                    cleanupNonRetainedAudio(for: &completedSession)
                    try store.saveSession(completedSession)
                    if completedSession.longFormThresholdSeconds != nil {
                        try? await voiceNoteCheckpointStore.delete(sessionID: completedSession.id)
                        realtimeDictationChunksDirectory = nil
                    }
                    exportRetainedAudioIfNeeded(for: completedSession)
                    transcript = savedTranscript
                } else {
                    resultCreatedAt = request.createdAt
                    transcript = nil
                }
                let result = DictationResult(
                    requestID: request.id,
                    sessionID: transcript?.sessionID,
                    text: delivery.text,
                    createdAt: resultCreatedAt,
                    engineIdentifier: transcriptEngineIdentifier,
                    source: completedSession?.source,
                    rewrite: delivery.rewrite
                )
                try store.saveResult(result)
                KeyboardDiagnosticsLog.record(DiagnosticsEvents.resultPersisted(
                    request: request.id, historyID: completedSession?.id, characters: delivery.text.count
                ))
                scheduleICloudSyncAfterLocalChange(reason: "dictation_completed")
                trace.reach(.delivering)
                if startedFromKeyboard {
                    deliverKeyboardTranscript(delivery.text, requestID: request.id)
                }
                try store.clearPendingRequest(matching: request.id)
                trace.reach(.completed)
                trace.finish(.saved)
                requestHistoryRefresh()
                lastTranscript = text
                activeRequest = nil
                activeSession = nil
                if let sessionID = completedSession?.id {
                    finishVoiceNoteLifecycle(sessionID: sessionID)
                }
                if usesPersistentKeyboardSession {
                    keyboardSessionKeeper.cancelSegment()
                }
                if startedFromKeyboard {
                    saveKeyboardRuntimeStatus(
                        isActive: canStartKeyboardRequestsInBackground,
                        activeRequestID: nil,
                        phase: .idle,
                        message: isKeyboardSessionArmed ? "Keyboard session ready" : "Ready",
                        supportsBackgroundStart: canStartKeyboardRequestsInBackground
                    )
                }
                transitionKeyboardSession(.requestFinished)
                resumeKeyboardSessionKeeperIfNeeded()
                statusText = "Ready"
                publishKeyboardSessionReadyIfAvailable()
                if startedFromKeyboard {
                    keyboardMicActivity.showCompletion(sessionID: keyboardMicSession.id)
                }
                liveDictationTranscript = ""
                realtimeDictationCommittedText = ""
                if let completedSession = try? store.recordingSession(requestID: request.id) {
                    let handoff = try? store.keyboardHandoffState()
                    if handoff?.requestID == request.id, handoff?.phase == .copyRequired {
                        await liveActivityController.offerForegroundCopy(session: completedSession, requestID: request.id)
                    } else {
                        await liveActivityController.end(
                            phase: "Completed", detail: "Transcript saved",
                            session: completedSession, dismissal: .immediate
                        )
                    }
                }
                clearPersistentKeyboardSessionRoute(for: request.id)
                AppTelemetry.signal(
                    "dictation_completed",
                    parameters: [
                        "engine": engine.identifier,
                        "empty": text.isEmpty ? "true" : "false"
                    ]
                )
            } catch {
                if let currentSession = activeSession ?? session {
                    guard let lifecycleRunnerID,
                          isCurrentVoiceNoteLifecycle(
                              sessionID: currentSession.id,
                              requestID: request.id,
                              runnerID: lifecycleRunnerID
                          )
                    else {
                        finishLifecycleLost(trace)
                        return
                    }
                }
                var failedVoiceNoteSession: RecordingSession?
                let failureReason = voiceNoteFailureReason(for: error)
                finishFailedDictation(trace, error: error, failure: failureReason, startedAt: transcriptionStartedAt)
                if var session = activeSession ?? session {
                    session = await persistVoiceNoteFailure(
                        session,
                        reason: failureReason,
                        message: error.localizedDescription
                    )
                    failedVoiceNoteSession = session
                    if session.isLongForm {
                        AppTelemetry.failure(
                            "long_voice_note_transcription_failed",
                            domain: .transcription,
                            stage: VoiceNoteFailureTelemetryPolicy.stage(
                                for: failureReason,
                                standard: "offline_transcription",
                                timeout: "offline_transcription_timeout"
                            ),
                            error: error,
                            reason: failureReason.rawValue,
                            isTimeout: failureReason == .timeout,
                            parameters: voiceNoteTelemetryParameters(
                                session: session,
                                checkpointCount: longVoiceNoteCheckpointCount
                            )
                        )
                    }
                }
                activeRequest = nil
                activeSession = nil
                try? store.clearPendingRequest(matching: request.id)
                try? store.clearPendingCommand(matching: request.id)
                saveKeyboardRuntimeStatus(
                    isActive: isKeyboardHandoffActive || usesPersistentKeyboardSession || canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .failed,
                    message: error.localizedDescription,
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
                transitionKeyboardSession(.requestFinished)
                resumeKeyboardSessionKeeperIfNeeded()
                publishKeyboardSessionReadyIfAvailable()
                clearPersistentKeyboardSessionRoute(for: request.id)
                        realtimeDictationRecorder?.cancel()
                realtimeDictationRecorder = nil
                abandonRealtimeDictationStream()
                if failedVoiceNoteSession?.protectedAudioUntilTranscriptCompletes != true,
                   let realtimeDictationChunksDirectory {
                    try? FileManager.default.removeItem(at: realtimeDictationChunksDirectory)
                    self.realtimeDictationChunksDirectory = nil
                }
                liveDictationTranscript = ""
                realtimeDictationCommittedText = ""
                clearKeyboardLiveTranscript()
                statusText = error.localizedDescription
                requestHistoryRefresh()
                AppTelemetry.failure(
                    "dictation_failed",
                    domain: .transcription,
                    stage: VoiceNoteFailureTelemetryPolicy.stage(
                        for: failureReason,
                        standard: "transcription",
                        timeout: "transcription_timeout"
                    ),
                    error: error,
                    reason: failureReason.rawValue,
                    isTimeout: failureReason == .timeout,
                    parameters: ["engine": engine.identifier]
                )
                try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: error.localizedDescription))
                if startedFromKeyboard {
                    saveKeyboardHandoff(
                        requestID: request.id,
                        phase: .failed,
                        message: error.localizedDescription
                    )
                }
            }
        }
        if let sessionID = session?.id, voiceNoteLifecycleRunner?.sessionID == sessionID {
            voiceNoteLifecycleRunner?.transcriptionTask = transcriptionTask
        }
    }

    @discardableResult
    func startMeetingRecording(title: String = "Untitled Meeting", requiresLiveActivity: Bool = false) -> UUID? {
        guard isTranscriptionModelReady else { return nil }
        guard !recordingStartupInProgress, !isRecording,
              !hasMeetingRecordingInProgress,
              !isMeetingTranscribing,
              !voiceNoteLifecycleState.isWorkActive,
              activeRequest == nil,
              statusText != "Transcribing",
              !isRemovingTranscriptionModel
        else { return nil }
        // A backgrounded Action Button start must not fire a haptic right
        // before activating the microphone; Action Button dictation never does.
        if UIApplication.shared.applicationState == .active {
            MuesliHaptics.dictationStart()
        }
        activeMeetingTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled Meeting"
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        var session = RecordingSession(kind: .meeting, title: activeMeetingTitle)
        if requiresLiveActivity { session.source = "action_button" }
        let operationID = UUID()
        session.keepsAudioRecording = MuesliPreferences.keepMeetingAudioRecordingsEnabled
        session.meetingOperationID = operationID
        do {
            try store.saveSession(session)
        } catch {
            meetingStatusText = error.localizedDescription
            return nil
        }
        activeSession = session
        historySnapshotGeneration &+= 1
        if !recordingSessions.contains(where: { $0.id == session.id }) {
            recordingSessions.insert(session, at: 0)
        }
        meetingStatusText = "Preparing"
        guard beginMeetingLifecycle(
            sessionID: session.id,
            event: .startRequested(session.id),
            operationID: operationID
        ) else {
            activeSession = nil
            recordingSessions.removeAll { $0.id == session.id }
            try? store.deleteRecordingSession(id: session.id)
            meetingStatusText = "A meeting is already active"
            return nil
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runMeetingStartup(session, requiresLiveActivity: requiresLiveActivity)
        }
        setMeetingStartupTask(task, sessionID: session.id)
        return session.id
    }

    private func runMeetingStartup(_ initialSession: RecordingSession, requiresLiveActivity: Bool = false) async {
        var session = initialSession

        do {
            try ensureMeetingLifecycleActive(sessionID: session.id)

            let audioURL = try store.newAudioFileURL(sessionID: session.id)
            let chunksDirectory = try meetingChunkDirectory(for: session.id)
            try? FileManager.default.removeItem(at: chunksDirectory)
            guard let operationID = meetingLifecycleRunner?.id,
                  let preparedSession = try store.transitionMeetingSession(
                    id: session.id,
                    expectedPhases: [.recording],
                    expectedOperationID: operationID,
                    update: { persisted in
                        persisted.audioFileName = audioURL.lastPathComponent
                        persisted.startedAt = .now
                    }
                  )
            else { throw CancellationError() }
            session = preparedSession
            activeSession = session
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            }

            try ensureMeetingLifecycleActive(sessionID: session.id)

            try await recorder.requestPermission()

            try ensureMeetingLifecycleActive(sessionID: session.id)

            if keyboardSessionKeeper.isRunning {
                keyboardSessionKeeper.stop(deactivateSession: true)
                if let sessionID = keyboardMicSession.id {
                    keyboardMicActivity.update(sessionID: sessionID, isRecording: false, isReady: false)
                }
                transitionKeyboardSession(.requestFinished)
                try? store.clearKeyboardRuntimeStatus()
            }

            try ensureMeetingLifecycleActive(sessionID: session.id)

            // Start audio before loading the VAD model. Loading it first took
            // ~4 s on picophone, past the window in which a backgrounded Action
            // Button intent may start audio ('!pla'). The VAD ignores samples
            // until it starts, so nothing it needs is lost.
            // Same order as an Action Button dictation: microphone first, then
            // the Live Activity, then meeting-only work (VAD) once audio flows.
            let vadSlot = StreamingVadControllerSlot()
            let meetingSessionID = session.id
            let streamingRecorder = try await startStreamingCapture(
                chunksDirectory: chunksDirectory,
                audioURL: audioURL,
                routeStage: "meeting recording",
                validateStartup: { try self.ensureMeetingLifecycleActive(sessionID: meetingSessionID) }
            ) { [weak self, vadSlot, meetingVadQueue] recorder in
                recorder.onRecordingFailure = { [weak self] failure in
                    Task { @MainActor in
                        self?.handleMeetingRecordingWriterFailure(failure)
                    }
                }
                recorder.onAudioSamples = { [vadSlot, meetingVadQueue] samples in
                    meetingVadQueue.async {
                        vadSlot.controller?.processAudio(samples)
                    }
                }
            }
            KeyboardDiagnosticsLog.record("meeting.audioStarted")
            let vadController: StreamingVadController
            do {
                let vadManager = try await VadManager()
                try ensureMeetingLifecycleActive(sessionID: session.id)
                vadController = StreamingVadController(vadManager: vadManager)
                vadController.onChunkBoundary = { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.rotateActiveMeetingChunk()
                    }
                }
                vadSlot.controller = vadController
                KeyboardDiagnosticsLog.record("meeting.vadReady")

                // Show Recording (timer, waveform, Stop) only once the meeting
                // can be stopped and saved. A Stop during the VAD load (up to
                // ~4 s cold) would cancel startup and discard the audio.
                if requiresLiveActivity {
                    let started = await liveActivityController.start(
                        session: session, requestID: nil, phase: "Recording", detail: "Meeting recording in progress"
                    )
                    guard started else {
                        throw ActionButtonCaptureError.unavailable("Enable Live Activities for meetings in Muesli and iOS Settings, then try again.")
                    }
                    try ensureMeetingLifecycleActive(sessionID: session.id)
                }
            } catch {
                vadSlot.controller?.stop()
                streamingRecorder.cancel()
                throw error
            }

            refreshAudioInputRoute()
            vadController.start()

            meetingRecorder = streamingRecorder
            meetingVadController = vadController
            meetingChunksDirectory = chunksDirectory
            meetingChunkTasks.removeAll(keepingCapacity: true)
            meetingChunkTranscriptions.removeAll(keepingCapacity: true)
            activeSession = session
            meetingStatusText = "Recording"
            guard transitionMeetingLifecycle(.recordingStarted(session.id)) else {
                vadController.stop()
                streamingRecorder.cancel()
                meetingRecorder = nil
                meetingVadController = nil
                throw CancellationError()
            }
            startMeetingMetering()
            prewarmModelIfNeeded(.meetingRecording)
            requestHistoryRefresh()
            AppTelemetry.signal("meeting_recording_started")
            if requiresLiveActivity {
                // The Action Button intent returns this activity's identifier once
                // startup finishes, so update it here. A detached start would race
                // that return and could replace the activity iOS is validating.
                await liveActivityController.update(
                    phase: "Recording",
                    detail: "Meeting recording in progress",
                    session: session
                )
            } else {
                Task {
                    await liveActivityController.start(
                        session: session,
                        requestID: nil,
                        phase: "Recording",
                        detail: "Meeting recording in progress"
                    )
                }
            }
        } catch is CancellationError {
            if requiresLiveActivity {
                await liveActivityController.end(phase: "Cancelled", detail: "Recording did not start", session: session, dismissal: .immediate)
            }
            guard isCurrentMeetingLifecycle(sessionID: session.id) else { return }
            abortCancelledMeeting(session)
        } catch {
            if requiresLiveActivity {
                await liveActivityController.end(phase: "Failed", detail: error.localizedDescription, session: session, dismissal: .immediate)
            }
            guard isCurrentMeetingLifecycle(sessionID: session.id) else { return }
            // Nothing was recorded, so keep no meeting row. Repeated failed
            // Action Button presses otherwise filled Meetings with empty entries.
            stopMetering()
            abortCancelledMeeting(session)
            meetingStatusText = error.localizedDescription
            AppTelemetry.failure(
                "meeting_recording_failed",
                domain: .meeting,
                stage: "recording_start",
                error: error
            )
        }
    }

    @discardableResult
    func stopCurrentMeetingRecording() -> Bool {
        guard let session = activeSession ?? persistedRecordingMeetingSession,
              session.kind == .meeting
        else { return false }

        switch meetingLifecycleState.phase {
        case .starting(let sessionID) where sessionID == session.id:
            return stopMeetingStartup(session)
        case .recording(let sessionID) where sessionID == session.id:
            guard meetingRecorder != nil else {
                reconcileMeetingRuntime(reason: "stop_requested_without_recorder")
                return false
            }
            stopMeetingRecording(queueForTranscription: true)
            return true
        case .stopping, .transcribing, .cancelling:
            AppTelemetry.failure(
                "meeting_capture_command_rejected",
                domain: .stateMachine,
                stage: "stop",
                reason: "lifecycle_not_stoppable",
                parameters: ["phase": meetingLifecycleState.phase.telemetryName]
            )
            return false
        case .starting, .recording:
            AppTelemetry.failure(
                "meeting_capture_command_rejected",
                domain: .stateMachine,
                stage: "stop",
                reason: "session_mismatch",
                parameters: ["phase": meetingLifecycleState.phase.telemetryName]
            )
            return false
        case .idle:
            guard isMeetingRecoveryNeeded, persistedRecordingMeetingSession?.id == session.id else {
                return false
            }
        }

        guard session.audioFileName != nil else {
            let failed: RecordingSession?
            do {
                failed = try store.transitionMeetingSession(
                    id: session.id,
                    expectedPhases: [.recording],
                    expectedOperationID: session.meetingOperationID,
                    update: { persisted in
                        persisted.endedAt = persisted.endedAt ?? .now
                        persisted.phase = .failed
                        persisted.errorMessage = "Meeting audio is unavailable. The stale recording state was cleared."
                        persisted.meetingOperationID = nil
                    }
                )
            } catch {
                failed = nil
            }
            activeSession = nil
            meetingStatusText = failed?.errorMessage ?? "Meeting recovery failed"
            requestHistoryRefresh()
            return failed != nil
        }

        meetingRecorder = nil
        meetingVadController = nil
        activeSession = nil
        stopMetering()
        let queued: RecordingSession?
        do {
            queued = try store.transitionMeetingSession(
                id: session.id,
                expectedPhases: [.recording],
                expectedOperationID: session.meetingOperationID,
                update: { persisted in
                    persisted.endedAt = .now
                    persisted.phase = .transcriptionQueued
                    persisted.errorMessage = nil
                    persisted.meetingOperationID = nil
                }
            )
        } catch {
            queued = nil
        }
        guard let queued else {
            requestHistoryRefresh()
            return false
        }
        requestHistoryRefresh()
        AppTelemetry.signal("meeting_recording_recovered_for_transcription")
        transcribeSession(queued)
        return true
    }

    /// The Live Activity stop control is shared by every capture kind -- the
    /// intent carries only a session ID and knows nothing about what it is
    /// stopping. Routes to whichever capture owns that session.
    func stopCaptureFromLiveActivity(sessionID: UUID) -> MeetingLiveActivityStopResult {
        if canStopMeetingCapture(sessionID: sessionID) {
            return stopMeetingRecordingFromLiveActivity(sessionID: sessionID)
        }

        guard let activeSession, activeSession.id == sessionID, isRecording else {
            // The recording already ended, or belongs to a session this
            // process no longer owns. The activity is stale either way.
            return .alreadyHandled
        }

        #if DEBUG && targetEnvironment(simulator)
        if waveformPreviewSessionID == sessionID {
            waveformPreviewStopRequested = true
            return .accepted
        }
        #endif
        stopRecording()
        AppTelemetry.signal(
            "capture_stopped_from_live_activity",
            parameters: ["session_kind": activeSession.kind.title]
        )
        return .accepted
    }

    func stopMeetingRecordingFromLiveActivity(sessionID: UUID) -> MeetingLiveActivityStopResult {
        guard canStopMeetingCapture(sessionID: sessionID) else {
            AppTelemetry.failure(
                "meeting_capture_command_rejected",
                domain: .stateMachine,
                stage: "live_activity_stop",
                reason: "session_not_stoppable"
            )
            return .alreadyHandled
        }
        guard stopCurrentMeetingRecording() else {
            AppTelemetry.failure(
                "meeting_capture_command_failed",
                domain: .stateMachine,
                stage: "live_activity_stop",
                reason: "stop_did_not_complete"
            )
            return .failed
        }
        AppTelemetry.signal("meeting_recording_stopped_from_live_activity")
        return .accepted
    }

    private func stopMeetingStartup(_ session: RecordingSession) -> Bool {
        MuesliHaptics.dictationStop()
        guard cancelMeetingLifecycle(sessionID: session.id) else { return false }
        abortCancelledMeeting(session)
        Task {
            await liveActivityController.end(
                phase: "Stopped",
                detail: "Meeting recording stopped before audio capture",
                session: session,
                dismissal: .immediate
            )
        }
        AppTelemetry.signal("meeting_recording_startup_stopped")
        return true
    }

    func cancelCurrentMeetingRecording() {
        guard isMeetingRecording || meetingRecorder != nil || activeSession?.kind == .meeting || persistedRecordingMeetingSession != nil else { return }
        guard let session = activeSession ?? persistedRecordingMeetingSession, session.kind == .meeting else { return }
        let latestSession = (try? store.recordingSession(id: session.id)) ?? session

        let didBeginCancellation: Bool
        if meetingLifecycleState.activeSessionID == nil {
            didBeginCancellation = beginMeetingLifecycle(
                sessionID: latestSession.id,
                event: .cancelRequested(latestSession.id)
            )
        } else {
            didBeginCancellation = cancelMeetingLifecycle(sessionID: latestSession.id)
        }
        guard didBeginCancellation else { return }
        MuesliHaptics.dictationStop()
        stopMetering()
        meetingStatusText = "Ready"

        meetingVadController?.stop()
        meetingRecorder?.cancel()
        meetingRecorder = nil
        meetingVadController = nil
        activeSession = nil
        cleanupMeetingChunks(cancelTasks: true)

        if let audioFileName = latestSession.audioFileName {
            try? store.deleteAudioFile(fileName: audioFileName)
        }
        try? store.deleteTranscript(for: latestSession.id)
        removeCachedTranscript(for: latestSession.id)
        try? store.deleteRecordingSession(id: latestSession.id)
        recordingSessions.removeAll { $0.id == latestSession.id }
        finishMeetingLifecycle(sessionID: latestSession.id)
        requestHistoryRefresh()
        Task {
            await liveActivityController.end(
                phase: "Discarded",
                detail: "Meeting recording discarded",
                session: latestSession,
                dismissal: .immediate
            )
        }
        AppTelemetry.signal("meeting_recording_discarded")
    }

    func stopMeetingRecording(queueForTranscription: Bool = true) {
        guard isMeetingRecording || meetingRecorder != nil else { return }
        guard var session = activeSession ?? persistedRecordingMeetingSession, session.kind == .meeting else { return }
        guard let operationID = meetingLifecycleRunner?.id else {
            reconcileMeetingRuntime(reason: "stop_without_operation_lease")
            return
        }
        guard transitionMeetingLifecycle(.stopRequested(session.id)) else { return }
        MuesliHaptics.dictationStop()
        stopMetering()
        meetingStatusText = "Finishing recording"

        do {
            meetingVadController?.stop()
            let stoppedAudio = meetingRecorder?.stop()
            meetingRecorder = nil
            meetingVadController = nil
            if let writerFailure = stoppedAudio?.writerFailure {
                throw VoiceNoteCaptureFailure.writer(writerFailure)
            }
            if let finalChunk = stoppedAudio?.finalChunk {
                scheduleMeetingChunkTranscription(
                    finalChunk,
                    sessionID: session.id,
                    operationID: operationID
                )
            }
            session.audioFileName = session.audioFileName ?? stoppedAudio?.retainedAudioURL?.lastPathComponent
            session.keepsAudioRecording = MuesliPreferences.keepMeetingAudioRecordingsEnabled
            session.endedAt = .now
            guard let queuedSession = try store.transitionMeetingSession(
                id: session.id,
                expectedPhases: [.recording],
                expectedOperationID: operationID,
                update: { persisted in
                    persisted.audioFileName = session.audioFileName
                    persisted.keepsAudioRecording = session.keepsAudioRecording
                    persisted.endedAt = session.endedAt
                    persisted.phase = .transcriptionQueued
                    persisted.errorMessage = nil
                    persisted.meetingOperationID = nil
                }
            ) else {
                cleanupMeetingChunks(cancelTasks: true)
                finishMeetingLifecycle(sessionID: session.id)
                requestHistoryRefresh()
                return
            }
            activeSession = queuedSession
            finishMeetingLifecycle(sessionID: session.id)
            requestHistoryRefresh()
            Task {
                await liveActivityController.end(
                    phase: "Stopped",
                    detail: "Meeting recording ended",
                    session: queuedSession,
                    dismissal: .immediate
                )
            }
            AppTelemetry.signal("meeting_recording_stopped", parameters: [
                "queued": "true",
                "automatic_transcription": queueForTranscription ? "true" : "false",
            ])
            if queueForTranscription {
                startMeetingTranscription(queuedSession, useStreamingChunks: true)
            } else {
                cleanupMeetingChunks(cancelTasks: true)
            }
        } catch {
            _ = try? store.transitionMeetingSession(
                id: session.id,
                expectedPhases: [.recording],
                expectedOperationID: operationID,
                update: { persisted in
                    persisted.phase = .failed
                    persisted.endedAt = persisted.endedAt ?? .now
                    persisted.errorMessage = error.localizedDescription
                    persisted.meetingOperationID = nil
                }
            )
            activeSession = nil
            meetingStatusText = error.localizedDescription
            cleanupMeetingChunks(cancelTasks: true)
            finishMeetingLifecycle(sessionID: session.id)
            requestHistoryRefresh()
            Task {
                await liveActivityController.end(
                    phase: "Stopped",
                    detail: "Meeting recording ended with an error",
                    session: session,
                    dismissal: .immediate
                )
            }
            AppTelemetry.failure(
                "meeting_recording_failed",
                domain: .meeting,
                stage: "stop",
                error: error
            )
        }
    }

    private func handleMeetingRecordingWriterFailure(_ failure: CheckpointingAudioWriterFailure) {
        guard isMeetingRecording else { return }
        meetingStatusText = "Audio could not be saved reliably. Finishing the meeting."
        AppTelemetry.failure(
            "meeting_recording_writer_failed",
            domain: .meeting,
            stage: "audio_write",
            reason: String(describing: failure)
        )
        stopMeetingRecording(queueForTranscription: false)
    }

    private func rotateActiveMeetingChunk() {
        guard isMeetingRecording, let session = activeSession, session.kind == .meeting else { return }
        guard let operationID = meetingLifecycleRunner?.id else { return }
        guard let chunk = meetingRecorder?.rotateChunk() else { return }
        meetingVadController?.notifyRotation()
        scheduleMeetingChunkTranscription(
            chunk,
            sessionID: session.id,
            operationID: operationID
        )
    }

    private func scheduleMeetingChunkTranscription(
        _ chunk: MeetingAudioChunk,
        sessionID: UUID,
        operationID: UUID
    ) {
        let task: Task<MeetingChunkTranscription?, Never> = Task { [engine] in
            do {
                let result = try await engine.transcribeDetailed(audioURL: chunk.url)
                try? FileManager.default.removeItem(at: chunk.url)
                return MeetingChunkTranscription(chunk: chunk, result: result)
            } catch {
                AppTelemetry.failure(
                    "meeting_chunk_transcription_failed",
                    domain: .transcription,
                    stage: "meeting_chunk",
                    error: error,
                    parameters: ["chunk_index": "\(chunk.index)"]
                )
                return nil
            }
        }
        meetingChunkTasks.append(task)

        Task { @MainActor [weak self] in
            guard let self, let transcription = await task.value else { return }
            self.meetingChunkTranscriptions.append(transcription)
            self.savePartialMeetingTranscript(
                sessionID: sessionID,
                operationID: operationID
            )
        }
    }

    private func savePartialMeetingTranscript(sessionID: UUID, operationID: UUID) {
        let merged = MeetingChunkTranscriptMerger.merge(meetingChunkTranscriptions)
        let text = postProcessTranscript(merged.text)
        guard !text.isEmpty else { return }
        guard isCurrentMeetingLifecycle(sessionID: sessionID, operationID: operationID) else { return }

        let transcript = Transcript(
            sessionID: sessionID,
            text: text,
            engineIdentifier: engine.identifier,
            speakerTranscript: nil,
            summaryText: nil,
            diarizationState: .processing,
            summaryState: MuesliPreferences.meetingSummariesEnabled ? .processing : .notStarted
        )
        guard (try? store.saveMeetingDraftTranscript(
            transcript,
            expectedOperationID: operationID
        )) == true else { return }
        cacheTranscript(transcript)
    }

    private func finalizeStreamingMeeting(_ initialSession: RecordingSession, operationID: UUID) {
        let backgroundTaskID = beginTranscriptionBackgroundTask()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                endTranscriptionBackgroundTask(matching: backgroundTaskID)
            }

            var session = initialSession
            do {
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                meetingStatusText = "Transcribing"
                for task in meetingChunkTasks {
                    if let transcription = await task.value,
                       !meetingChunkTranscriptions.contains(where: { $0.chunk.index == transcription.chunk.index }) {
                        meetingChunkTranscriptions.append(transcription)
                    }
                }
                meetingChunkTasks.removeAll(keepingCapacity: false)
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)

                let mergedTranscription = MeetingChunkTranscriptMerger.merge(meetingChunkTranscriptions)
                let text = postProcessTranscript(mergedTranscription.text)
                if let latestSession = try? store.recordingSession(id: session.id) {
                    session.manualNotes = latestSession.manualNotes
                }
                let audioURL = try session.audioFileName.map { try store.audioFileURL(fileName: $0) }
                let finalTranscript = try await finalizeMeetingTranscript(
                    session: session,
                    text: text,
                    detailedTranscription: DetailedTranscriptionResult(
                        text: text,
                        duration: mergedTranscription.duration,
                        tokens: mergedTranscription.tokens
                    ),
                    audioURL: audioURL,
                    operationID: operationID
                )
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)

                session.phase = .completed
                session.meetingOperationID = nil
                session.title = finalTranscript.resolvedTitle
                session.transcriptID = finalTranscript.transcript.id
                session.engineIdentifier = engine.identifier
                session.errorMessage = nil
                cleanupNonRetainedAudio(for: &session)
                guard try store.completeMeetingSession(
                    session,
                    transcript: finalTranscript.transcript,
                    expectedOperationID: operationID
                ) else {
                    meetingStatusText = "Ready"
                    cleanupMeetingChunks()
                    return
                }
                cacheTranscript(finalTranscript.transcript)
                scheduleICloudSyncAfterLocalChange(reason: "meeting_completed")
                cleanupMeetingChunks()
                meetingStatusText = "Ready"
                await liveActivityController.end(
                    phase: "Completed",
                    detail: finalTranscript.transcript.summaryText == nil ? "Meeting transcript saved" : "Meeting notes saved",
                    session: session
                )
                AppTelemetry.signal("meeting_transcription_completed", parameters: [
                    "engine": engine.identifier,
                    "empty": text.isEmpty ? "true" : "false",
                    "diarized": finalTranscript.transcript.diarizationState == .completed ? "true" : "false",
                    "summarized": finalTranscript.transcript.summaryState == .completed ? "true" : "false",
                    "chunked": "true"
                ])
                finishMeetingLifecycle(sessionID: session.id)
                requestHistoryRefresh()
            } catch is CancellationError {
                if activeSession?.id == session.id {
                    activeSession = nil
                }
                if isCurrentMeetingLifecycle(sessionID: session.id, operationID: operationID) {
                    finishMeetingLifecycle(sessionID: session.id)
                }
                cleanupMeetingChunks()
                meetingStatusText = "Ready"
                requestHistoryRefresh()
            } catch {
                guard isCurrentMeetingLifecycle(sessionID: session.id, operationID: operationID) else {
                    cleanupMeetingChunks()
                    meetingStatusText = "Ready"
                    requestHistoryRefresh()
                    return
                }

                _ = try? store.transitionMeetingSession(
                    id: session.id,
                    expectedPhases: [.transcribing],
                    expectedOperationID: operationID,
                    update: { persisted in
                        persisted.phase = .failed
                        persisted.errorMessage = error.localizedDescription
                        persisted.meetingOperationID = nil
                    }
                )
                cleanupMeetingChunks()
                meetingStatusText = error.localizedDescription
                await liveActivityController.end(
                    phase: "Failed",
                    detail: "Transcription failed",
                    session: session
                )
                AppTelemetry.failure(
                    "meeting_transcription_failed",
                    domain: .transcription,
                    stage: "meeting_finalize_chunked",
                    error: error,
                    parameters: [
                        "engine": engine.identifier,
                        "chunked": "true"
                    ]
                )
                finishMeetingLifecycle(sessionID: session.id)
                requestHistoryRefresh()
            }
        }
        setMeetingFinalizationTask(task, sessionID: initialSession.id)
    }

    var isAudioImportPresented = false
    var audioImportNavigationID: UUID?
    var audioImportDestination: AudioImportDestination = .voiceNote
    var pendingAudioImports: [AudioImportInbox.Item] = []
    var audioImportError: String?
    var audioImportErrorDetails: String?
    var isImportingAudio = false
    private var receivingAudioCount = 0
    var isReceivingAudio: Bool { receivingAudioCount > 0 }
    var canImportAudio: Bool { !isImportingAudio && canAcceptImportedTranscription }
    private var canAcceptImportedTranscription: Bool {
        isTranscriptionModelReady && canSelectTranscriptionModelsFromKeyboard
            && !recordingStartupInProgress
    }

    enum AudioImportHandoffError: LocalizedError {
        case busy
        var errorDescription: String? {
            "Finish the current recording or transcription, then try importing again. Your audio is saved."
        }
    }

    func validateAudioImportHandoff() throws {
        guard canAcceptImportedTranscription else { throw AudioImportHandoffError.busy }
    }
    private var audioImportTask: Task<Void, Never>?

    func reportAudioImportError(_ error: Error, stage: String) {
        let nsError = error as NSError
        guard !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) else { return }
        if let described = error as? LocalizedError, let description = described.errorDescription {
            audioImportError = description
        } else if stage == "Decode audio" {
            audioImportError = "This audio could not be decoded. Try exporting it as M4A or WAV."
        } else if stage == "Choose file" || stage == "Copy from Files" {
            audioImportError = "Couldn’t read this file from Files. Download it to On My \(DeviceKind.name), then try again."
        } else {
            audioImportError = "Couldn’t finish importing the audio. Your source file is unchanged."
        }
        var details = "\(stage): \(nsError.domain) (\(nsError.code))"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details += " · \(underlying.domain) (\(underlying.code))"
        }
        audioImportErrorDetails = details
    }

    func refreshAudioImports() {
        do { pendingAudioImports = try AudioImportInbox.items() }
        catch { reportAudioImportError(error, stage: "Read saved imports") }
    }

    func receiveAudioFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        receivingAudioCount += 1
        Task {
            defer {
                receivingAudioCount -= 1
                if access { url.stopAccessingSecurityScopedResource() }
            }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try AudioImportInbox.enqueue(url)
                }.value
                refreshAudioImports()
            } catch { reportAudioImportError(error, stage: "Copy from Files") }
        }
    }

    func dismissAudioImport(_ item: AudioImportInbox.Item) {
        do { try AudioImportInbox.remove(item); refreshAudioImports() }
        catch { reportAudioImportError(error, stage: "Remove import") }
    }

    func cancelAudioImport() { audioImportTask?.cancel() }

    func importAudio(_ item: AudioImportInbox.Item, destination: AudioImportDestination = .voiceNote) {
        guard canImportAudio else { return }
        isImportingAudio = true
        audioImportError = nil
        audioImportTask = Task {
            defer { isImportingAudio = false; audioImportTask = nil }
            var stage = "Read saved import"
            do {
                try validateAudioImportHandoff()
                // A published session is authoritative if the app stopped before inbox cleanup.
                if let existing = try store.activeRecordingSession(id: item.id) {
                    try AudioImportInbox.remove(item)
                    refreshAudioImports()
                    transcribeImportedSession(existing)
                    audioImportNavigationID = existing.id
                    return
                }
                let source = try AudioImportInbox.audioURL(item)
                stage = "Decode audio"
                let (wav, duration) = try await AudioFileImporter.convert(sourceURL: source)
                defer { try? FileManager.default.removeItem(at: wav) }
                try Task.checkCancellation()
                // Decoding and copying both suspend. Keep the inbox item until
                // the recording workflow can accept the completed import.
                try validateAudioImportHandoff()
                stage = "Save imported audio"
                let destinationURL = try store.newAudioFileURL(sessionID: item.id)
                var saved = false
                defer { if !saved { try? FileManager.default.removeItem(at: destinationURL) } }
                try await AudioFileImporter.copyConvertedAudio(from: wav, to: destinationURL)
                try Task.checkCancellation()
                try validateAudioImportHandoff()
                // No suspension between the final guard and transcription startup.
                let session = destination.session(id: item.id, title: item.title,
                    duration: duration, audioFileName: destinationURL.lastPathComponent)
                try store.saveSession(session)
                saved = true
                try AudioImportInbox.remove(item)
                refreshAudioImports()
                requestHistoryRefresh()
                transcribeImportedSession(session)
                audioImportNavigationID = session.id
            } catch is CancellationError {
                // Keep the inbox copy so the user can retry without finding the original again.
            } catch { reportAudioImportError(error, stage: stage) }
        }
    }

    private func transcribeImportedSession(_ session: RecordingSession) {
        audioImportDestination = session.kind == .meeting ? .meeting : .voiceNote
        if session.kind == .meeting {
            transcribeSession(session)
        } else if session.phase == .transcriptionQueued {
            transcribeSavedVoiceNote(sessionID: session.id, isInitialImport: true)
        } else if session.canRetryVoiceNoteTranscription {
            retryVoiceNoteTranscription(sessionID: session.id)
        }
    }

    func transcribeSession(_ session: RecordingSession) {
        startMeetingTranscription(session, useStreamingChunks: false)
    }

    private func startMeetingTranscription(_ queuedSession: RecordingSession, useStreamingChunks: Bool) {
        guard isTranscriptionModelReady, !voiceNoteLifecycleState.isWorkActive,
              activeRequest == nil, statusText != "Transcribing", !recordingStartupInProgress else { return }
        guard !isRecording,
              !hasMeetingRecordingInProgress,
              !isMeetingTranscribing,
              !isRemovingTranscriptionModel
        else { return }
        guard let audioFileName = queuedSession.audioFileName else { return }
        let operationID = UUID()
        let session: RecordingSession
        do {
            guard let transitioned = try store.transitionMeetingSession(
                id: queuedSession.id,
                expectedPhases: [.transcriptionQueued, .failed],
                update: { persisted in
                    persisted.phase = .transcribing
                    persisted.errorMessage = nil
                    persisted.meetingOperationID = operationID
                }
            ) else { return }
            session = transitioned
        } catch {
            meetingStatusText = error.localizedDescription
            return
        }
        guard beginMeetingLifecycle(
            sessionID: session.id,
            event: .transcriptionStarted(session.id),
            operationID: operationID
        ) else {
            _ = try? store.transitionMeetingSession(
                id: session.id,
                expectedPhases: [.transcribing],
                expectedOperationID: operationID,
                update: { persisted in
                    persisted.phase = .transcriptionQueued
                    persisted.meetingOperationID = nil
                }
            )
            return
        }
        activeSession = session
        requestHistoryRefresh()
        meetingStatusText = "Transcribing"
        if useStreamingChunks {
            finalizeStreamingMeeting(session, operationID: operationID)
            return
        }

        let backgroundTaskID = beginTranscriptionBackgroundTask()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                endTranscriptionBackgroundTask(matching: backgroundTaskID)
            }

            do {
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                let audioURL = try store.audioFileURL(fileName: audioFileName)
                let outcome = try await runOfflineTranscriptionJob(
                    audioURL: audioURL,
                    onProgress: { [weak self] update in
                        guard let self else { return }
                        self.meetingStatusText = self.transcriptionStatusMessage(for: update)
                    }
                ) { [weak self] in
                    guard let self else { return }
                    let message = "Transcription stalled. Try again."
                    _ = try? self.store.transitionMeetingSession(
                        id: session.id,
                        expectedPhases: [.transcribing],
                        expectedOperationID: operationID,
                        update: { persisted in
                            persisted.phase = .failed
                            persisted.errorMessage = message
                            persisted.meetingOperationID = nil
                        }
                    )
                    self.meetingStatusText = message
                    Task {
                        await self.liveActivityController.end(
                            phase: "Failed",
                            detail: "Transcription stalled",
                            session: session
                        )
                    }
                    AppTelemetry.failure(
                        "meeting_transcription_failed",
                        domain: .transcription,
                        stage: "meeting_transcription_timeout",
                        reason: "timeout",
                        isTimeout: true,
                        parameters: ["engine": self.engine.identifier]
                    )
                    self.finishMeetingLifecycle(sessionID: session.id)
                    self.requestHistoryRefresh()
                } operation: { [engine] progress in
                    try await engine.transcribeDetailed(audioURL: audioURL, progress: progress)
                }
                guard case .completed(let detailedTranscription) = outcome else { return }
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                var completedSession = session
                let text = postProcessTranscript(detailedTranscription.text)
                if let latestSession = try? store.recordingSession(id: session.id) {
                    completedSession.manualNotes = latestSession.manualNotes
                }
                let finalTranscript = try await finalizeMeetingTranscript(
                    session: completedSession,
                    text: text,
                    detailedTranscription: DetailedTranscriptionResult(
                        text: text,
                        duration: detailedTranscription.duration,
                        tokens: detailedTranscription.tokens
                    ),
                    audioURL: audioURL,
                    operationID: operationID
                )
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                completedSession.phase = .completed
                completedSession.meetingOperationID = nil
                completedSession.title = finalTranscript.resolvedTitle
                completedSession.transcriptID = finalTranscript.transcript.id
                completedSession.engineIdentifier = engine.identifier
                completedSession.errorMessage = nil
                cleanupNonRetainedAudio(for: &completedSession)
                guard try store.completeMeetingSession(
                    completedSession,
                    transcript: finalTranscript.transcript,
                    expectedOperationID: operationID
                ) else { return }
                cacheTranscript(finalTranscript.transcript)
                scheduleICloudSyncAfterLocalChange(reason: "meeting_completed")
                meetingStatusText = "Ready"
                await liveActivityController.end(
                    phase: "Completed",
                    detail: finalTranscript.transcript.summaryText == nil ? "Meeting transcript saved" : "Meeting notes saved",
                    session: session
                )
                AppTelemetry.signal("meeting_transcription_completed", parameters: [
                    "engine": engine.identifier,
                    "empty": text.isEmpty ? "true" : "false",
                    "diarized": finalTranscript.transcript.diarizationState == .completed ? "true" : "false",
                    "summarized": finalTranscript.transcript.summaryState == .completed ? "true" : "false"
                ])
                finishMeetingLifecycle(sessionID: session.id)
                requestHistoryRefresh()
            } catch is CancellationError {
                if activeSession?.id == session.id {
                    activeSession = nil
                }
                if isCurrentMeetingLifecycle(sessionID: session.id, operationID: operationID) {
                    finishMeetingLifecycle(sessionID: session.id)
                }
                meetingStatusText = "Ready"
                requestHistoryRefresh()
            } catch {
                guard isCurrentMeetingLifecycle(sessionID: session.id, operationID: operationID) else { return }
                _ = try? store.transitionMeetingSession(
                    id: session.id,
                    expectedPhases: [.transcribing],
                    expectedOperationID: operationID,
                    update: { persisted in
                        persisted.phase = .failed
                        persisted.errorMessage = error.localizedDescription
                        persisted.meetingOperationID = nil
                    }
                )
                meetingStatusText = error.localizedDescription
                await liveActivityController.end(
                    phase: "Failed",
                    detail: "Transcription failed",
                    session: session
                )
                AppTelemetry.failure(
                    "meeting_transcription_failed",
                    domain: .transcription,
                    stage: "meeting_transcription",
                    error: error,
                    parameters: ["engine": engine.identifier]
                )
                finishMeetingLifecycle(sessionID: session.id)
                requestHistoryRefresh()
            }
        }
        setMeetingFinalizationTask(task, sessionID: session.id)
    }

    private struct FinalizedMeetingTranscript {
        let transcript: Transcript
        let resolvedTitle: String?
    }

    private func finalizeMeetingTranscript(
        session: RecordingSession,
        text: String,
        detailedTranscription: DetailedTranscriptionResult,
        audioURL: URL?,
        operationID: UUID
    ) async throws -> FinalizedMeetingTranscript {
        var speakerTranscript: String?
        var diarizationState: MeetingProcessingState = audioURL == nil ? .unavailable : .processing
        var diarizationErrorMessage: String?

        if let audioURL {
            try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
            meetingStatusText = "Diarizing"
            do {
                let diarizationSegments = try await engine.diarize(audioURL: audioURL)
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                speakerTranscript = MeetingTranscriptFormatter.speakerTranscript(
                    transcription: detailedTranscription,
                    diarizationSegments: diarizationSegments,
                    meetingStart: session.startedAt ?? session.createdAt
                )
                diarizationState = .completed
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                speakerTranscript = nil
                diarizationState = .failed
                diarizationErrorMessage = error.localizedDescription
                AppTelemetry.failure(
                    "meeting_diarization_failed",
                    domain: .transcription,
                    stage: "meeting_diarization",
                    error: error
                )
            }
            try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
        }

        var summaryText: String?
        var summaryState: MeetingProcessingState = MuesliPreferences.meetingSummariesEnabled ? .processing : .notStarted
        var summaryBackend: String?
        var summaryModel: String?
        var summaryErrorMessage: String?
        var resolvedTitle = session.title

        if MuesliPreferences.meetingSummariesEnabled {
            try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
            meetingStatusText = "Summarizing"
            let summarySource = speakerTranscript?.isEmpty == false ? speakerTranscript! : text
            let summaryConfiguration = MeetingSummaryConfiguration.current()
            do {
                let summary = try await MeetingSummaryClient.summarize(
                    transcript: summarySource,
                    meetingTitle: session.title ?? session.kind.title,
                    manualNotesToRetain: session.manualNotes,
                    configuration: summaryConfiguration
                )
                try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
                summaryText = summary.notes
                summaryState = .completed
                summaryBackend = summary.backend.rawValue
                summaryModel = summary.model
                if !summary.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolvedTitle = summary.title
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summaryText = MeetingSummaryClient.failureNotes(
                    transcript: summarySource,
                    meetingTitle: session.title ?? session.kind.title,
                    error: error,
                    manualNotes: session.manualNotes
                )
                summaryState = .failed
                let backend = summaryConfiguration.backend
                summaryBackend = backend.rawValue
                summaryModel = summaryConfiguration.model
                summaryErrorMessage = error.localizedDescription
                AppTelemetry.failure(
                    "meeting_summary_failed",
                    domain: .summary,
                    stage: "meeting_summary",
                    error: error,
                    parameters: [
                        "backend": summaryBackend ?? "unknown",
                        "model": SummaryModelPreset.telemetryIdentifier(
                            for: summaryModel ?? "",
                            backend: backend
                        )
                    ]
                )
            }
            try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
        }

        let transcript = Transcript(
            sessionID: session.id,
            text: text,
            engineIdentifier: engine.identifier,
            speakerTranscript: speakerTranscript,
            summaryText: summaryText,
            diarizationState: diarizationState,
            diarizationErrorMessage: diarizationErrorMessage,
            summaryState: summaryState,
            summaryBackend: summaryBackend,
            summaryModel: summaryModel,
            summaryErrorMessage: summaryErrorMessage
        )
        try ensureMeetingLifecycleActive(sessionID: session.id, operationID: operationID)
        return FinalizedMeetingTranscript(transcript: transcript, resolvedTitle: resolvedTitle)
    }

    private func meetingChunkDirectory(for sessionID: UUID) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-meeting-chunks", isDirectory: true)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func cleanupMeetingChunks(cancelTasks: Bool = false) {
        if cancelTasks {
            meetingChunkTasks.forEach { $0.cancel() }
        }
        if let meetingChunksDirectory {
            try? FileManager.default.removeItem(at: meetingChunksDirectory)
        }
        meetingChunksDirectory = nil
        meetingChunkTasks.removeAll(keepingCapacity: false)
        meetingChunkTranscriptions.removeAll(keepingCapacity: false)
    }

    private func abortCancelledMeeting(_ session: RecordingSession) {
        let session = (try? store.recordingSession(id: session.id)) ?? session
        cleanupMeetingChunks(cancelTasks: true)
        if let audioFileName = session.audioFileName {
            try? store.deleteAudioFile(fileName: audioFileName)
        }
        try? store.deleteTranscript(for: session.id)
        removeCachedTranscript(for: session.id)
        try? store.deleteRecordingSession(id: session.id)
        activeSession = nil
        meetingRecorder = nil
        meetingVadController = nil
        meetingStatusText = "Ready"
        finishMeetingLifecycle(sessionID: session.id)
        requestHistoryRefresh()
    }

    private func startMetering(update: @escaping @MainActor (Double) -> Void) {
        beginMetering(
            readPower: { [weak self] in
                guard let self else { return -160 }
                if self.keyboardSessionKeeper.isRecordingSegment {
                    return Double(self.keyboardSessionKeeper.currentPower())
                }
                return Double(self.realtimeDictationRecorder?.currentPower() ?? self.recorder.currentPower())
            },
            update: update
        )
    }

    private func beginMetering(
        readPower: @escaping @MainActor () -> Double,
        update: @escaping @MainActor (Double) -> Void
    ) {
        meteringTask?.cancel()
        meteringTask = Task { @MainActor [weak self] in
            var smoothedLevel = 0.0

            while !Task.isCancelled {
                // The callbacks intentionally capture the coordinator weakly.
                // End this unstructured loop when its owner disappears instead
                // of leaving a 20 Hz orphan task alive for the process lifetime.
                guard self != nil else { return }
                let normalized = min(max((readPower() + 50) / 50, 0), 1)
                // 0.62 at 12.5 Hz (80 ms, matching MuesliWaveformLevelThrottle) preserves response feel while
                // cutting MainActor metering wakeups by 38% vs 20 Hz.
                smoothedLevel = (0.62 * normalized) + (0.38 * smoothedLevel)
                update(smoothedLevel)
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func startRecordingTimer(startedAt: Date) {
        recordingTimerTask?.cancel()
        recordingTimerStartedAt = startedAt
        recordingElapsedTime = currentRecordingElapsedTime()
        recordingTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = self.currentRecordingElapsedTime()
                self.recordingElapsedTime = elapsed
                let fractionalSecond = elapsed - elapsed.rounded(.down)
                let delay = max(0.05, 1 - fractionalSecond)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = nil
        recordingTimerStartedAt = nil
        recordingElapsedTime = 0
    }

    private func currentRecordingElapsedTime(now: Date = .now) -> TimeInterval {
        VoiceNoteElapsedClock.exactElapsed(
            startedAt: recordingTimerStartedAt,
            now: now,
            fallback: recordingElapsedTime
        )
    }

    private func offlineTranscriptionTimeout(for audioURL: URL?) -> TimeInterval {
        guard let audioURL,
              let audioFile = try? AVAudioFile(forReading: audioURL),
              audioFile.fileFormat.sampleRate > 0
        else {
            return Self.offlineTranscriptionNoProgressTimeout
        }

        let duration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        return min(max(Self.offlineTranscriptionNoProgressTimeout, duration * 2), 300)
    }

    private func transcriptionStatusMessage(
        for update: TranscriptionProgressUpdate,
        fallback: String = "Transcribing"
    ) -> String {
        guard let fraction = update.fractionCompleted, fraction > 0, fraction < 1 else {
            return update.message ?? fallback
        }
        return "\(update.message ?? fallback) \(Int((fraction * 100).rounded()))%"
    }

    private func runOfflineTranscriptionJob<Output: Sendable>(
        audioURL: URL,
        onProgress: (@MainActor @Sendable (TranscriptionProgressUpdate) -> Void)? = nil,
        onTimeout: @escaping @MainActor @Sendable () -> Void,
        operation: @escaping @Sendable (@escaping @Sendable (TranscriptionProgressUpdate) -> Void) async throws -> Output
    ) async throws -> OfflineTranscriptionJobOutcome<Output> {
        let tracker = OfflineTranscriptionProgressTracker()
        let timeout = offlineTranscriptionTimeout(for: audioURL)
        let control = OfflineTranscriptionJobControl<Output>()
        let progressHandler: @Sendable (TranscriptionProgressUpdate) -> Void = { update in
            Task {
                await tracker.record(update)
            }
            guard let onProgress else { return }
            Task { @MainActor in
                guard !control.isFinished else { return }
                onProgress(update)
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                control.setContinuation(continuation)

                let transcriptionTask = Task {
                    do {
                        let output = try await operation(progressHandler)
                        control.resume(returning: .completed(output))
                    } catch {
                        control.resume(throwing: error)
                    }
                }
                control.setTranscriptionTask(transcriptionTask)

                let watchdogTask = Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        if await tracker.hasNoProgress(for: timeout) {
                            guard control.claimTimeout() else { return }
                            await onTimeout()
                            control.completeTimeout()
                            return
                        }
                    }
                }
                control.setWatchdogTask(watchdogTask)
            }
        } onCancel: {
            control.cancel()
        }
    }

    private func keyboardTranscriptionProgressUpdate(
        requestID: UUID,
        startedFromKeyboard: Bool,
        update: TranscriptionProgressUpdate
    ) {
        // Keep backend progress out of the quick-note UI and preserve its busy state.
        let message = transcriptionStatusMessage(for: update)
        statusText = "Transcribing"
        try? store.saveStatus(.init(requestID: requestID, phase: .transcribing, message: message))
        if startedFromKeyboard {
            saveKeyboardHandoff(requestID: requestID, phase: .transcribingStarted, message: message)
            saveKeyboardRuntimeStatus(
                isActive: true,
                activeRequestID: requestID,
                phase: .transcribing,
                message: message,
                supportsBackgroundStart: canStartKeyboardRequestsInBackground
            )
        }
    }

    /// Where a dictation was started, for the remote processing rule that the keyboard needs Full Access.
    private func remoteProcessingOrigin(startedFromKeyboard: Bool, source: String?) -> RemoteDictationOrigin {
        .resolve(
            startedFromKeyboard: startedFromKeyboard,
            isActionButton: ActionButtonCaptureSource.isActionButton(source),
            keyboardHasFullAccess: (try? store.keyboardExtensionStatus())?.hasOpenAccess
        )
    }

    private func prewarmRemoteProcessing(startedFromKeyboard: Bool, source: String?) {
        let origin = remoteProcessingOrigin(startedFromKeyboard: startedFromKeyboard, source: source)
        Task { await RemoteTranscriptionService.shared.prewarm(origin: origin) }
    }

    /// The one path that can use the Custom LLM endpoint. Recovery, retries, notepad bursts, long voice notes,
    /// meetings and the onboarding test stay on the phone.
    private func runKeyboardTranscriptionJob(
        audioURL: URL,
        request: DictationRequest,
        startedFromKeyboard: Bool,
        source: String?
    ) async throws -> OfflineTranscriptionJobOutcome<RemoteTranscriptionOrchestrator.Outcome> {
        let origin = remoteProcessingOrigin(startedFromKeyboard: startedFromKeyboard, source: source)
        return try await runOfflineTranscriptionJob(
            audioURL: audioURL,
            onProgress: { [weak self] update in
                self?.keyboardTranscriptionProgressUpdate(
                    requestID: request.id,
                    startedFromKeyboard: startedFromKeyboard,
                    update: update
                )
            },
            onTimeout: {}
        ) { [engine] progress in
            try await RemoteTranscriptionService.shared.transcribe(audioURL: audioURL, origin: origin) {
                try await engine.transcribe(audioURL: audioURL, progress: progress)
            }
        }
    }

    private func cleanupNonRetainedAudio(for session: inout RecordingSession) {
        guard !session.protectedAudioUntilTranscriptCompletes,
              !session.keepsAudioRecording,
              let audioFileName = session.audioFileName
        else { return }

        // As above: keep the reference if the file survived, so the recording
        // stays owned by its session rather than becoming an orphan.
        guard (try? store.deleteAudioFile(fileName: audioFileName)) != nil else { return }
        session.audioFileName = nil
    }

    private func discardAudio(for session: inout RecordingSession) {
        guard let audioFileName = session.audioFileName else { return }
        // The reference is only cleared once the file is actually gone.
        // Clearing it after a failed delete is what strands a recording on
        // disk with nothing pointing at it.
        guard (try? store.deleteAudioFile(fileName: audioFileName)) != nil else { return }
        session.audioFileName = nil
        session.keepsAudioRecording = false
    }

    private func exportRetainedAudioIfNeeded(for session: RecordingSession) {
        guard session.keepsAudioRecording,
              let audioFileName = session.audioFileName
        else { return }

        _ = try? store.exportAudioFileToDocuments(fileName: audioFileName)
    }

    private func startMeetingMetering() {
        beginMetering(
            readPower: { [weak self] in
                Double(self?.meetingRecorder?.currentPower() ?? -160)
            },
            update: { [weak self] level in
                guard let self else { return }
                self.inputLevel = level
                if let sessionID = self.activeMeetingSessionID {
                    self.publishLiveActivityWaveform(level, sessionID: sessionID)
                }
            }
        )
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Explicit simulator fixture: exercises the real meter publisher and system
    /// Live Activity using synthetic levels, without recording microphone audio.
    func startLiveActivityWaveformPreviewIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-island-waveform"),
              UIApplication.shared.applicationState == .active,
              waveformPreviewTask == nil else { return }
        // Retain the one-shot task across foreground/background view updates.
        waveformPreviewTask = Task { [weak self] in
            await self?.previewLiveActivityWaveform()
        }
    }

    private func previewLiveActivityWaveform() async {
        if let startupLiveActivityCleanupTask { await startupLiveActivityCleanupTask.value }
        UserDefaults.standard.set(true, forKey: MuesliPreferences.liveActivitiesForDictationsKey)
        waveformPreviewBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Waveform simulator preview") { [weak self] in
            Task { @MainActor in
                // Expiration releases the allowance; the synthetic fixture may
                // resume when XCTest foregrounds it. Never keep an expired task.
                self?.endWaveformPreviewBackgroundTask()
            }
        }
        defer { endWaveformPreviewBackgroundTask() }
        let previewRequestID = UUID()
        let session = RecordingSession(requestID: previewRequestID, kind: .keyboardDictation, startedAt: .now, phase: .recording, source: "action_button")
        // This fixture has no audio background mode to extend its lifetime.
        // Persist its known transcript while foregrounded; a slow CI run can
        // exhaust the background allowance before the copy phase is displayed.
        do {
            try store.saveSession(session)
            if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-island-copy") {
                try store.saveResult(DictationResult(requestID: previewRequestID, text: "Muesli copy verification", engineIdentifier: "test", source: "action_button"))
            }
        } catch {
            KeyboardDiagnosticsLog.record("preview.persistFailed", ["error": String(describing: error)])
            waveformPreviewFailure = "Preview storage failed: \(error)"
            return
        }
        activeSession = session
        waveformPreviewSessionID = session.id
        waveformPreviewStopRequested = false
        defer { waveformPreviewSessionID = nil }
        guard await liveActivityController.start(session: session, requestID: nil, phase: "Listening", detail: "Simulator waveform preview") else {
            waveformPreviewFailure = "Preview Live Activity could not start"
            isRecording = false
            activeSession = nil
            return
        }
        isRecording = true
        let began = ProcessInfo.processInfo.systemUptime
        beginMetering(readPower: {
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            if elapsed < 5 || elapsed >= 12 { return -80 }
            return (0.65 + 0.3 * sin(elapsed * 9)) * 50 - 50
        }, update: { [weak self] level in
            self?.publishLiveActivityWaveform(level, sessionID: session.id)
        })
        // Keep Listening until the real Live Activity Stop intent arrives.
        // UI rendering on a loaded CI host must not advance this fixture.
        while !waveformPreviewStopRequested, !Task.isCancelled,
              ProcessInfo.processInfo.systemUptime - began < 90 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard waveformPreviewStopRequested else {
            isRecording = false
            stopMetering()
            activeSession = nil
            await liveActivityController.end(phase: "Ended", detail: "Preview timed out", session: session, dismissal: .immediate)
            return
        }
        isRecording = false
        stopMetering()
        await liveActivityController.update(phase: "Transcribing", detail: "Processing preview", session: session)
        // The fixture records no audio and can be suspended in the background.
        // Let XCTest finish synthetic transcription after foregrounding the app,
        // without a timer advancing or expiring the processing state.
        waveformPreviewIsProcessing = true
        // Do not race XCTest's foreground/idle wait against a wall-clock deadline.
        // Release background execution while waiting for an explicit test action.
        finishWaveformPreview = { [weak self] in
            guard let self else { return }
            self.finishWaveformPreview = nil
            self.waveformPreviewIsProcessing = false
            self.activeSession = nil
            Task { @MainActor in
                if ProcessInfo.processInfo.arguments.contains("--muesli-ui-testing-island-copy") {
                    await self.liveActivityController.offerForegroundCopy(
                        session: session,
                        requestID: previewRequestID,
                        displayDuration: .seconds(60),
                        onPublished: { [weak self] in
                            self?.waveformPreviewCopyPublished = true
                        }
                    )
                } else {
                    await self.liveActivityController.end(phase: "Ended", detail: "Preview ended", session: session, dismissal: .immediate)
                }
            }
        }
    }

    private func endWaveformPreviewBackgroundTask() {
        guard waveformPreviewBackgroundTask != .invalid else { return }
        let token = waveformPreviewBackgroundTask
        waveformPreviewBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }
    #endif

    private func publishLiveActivityWaveform(_ level: Double, sessionID: UUID) {
        guard isRecording || isMeetingRecording,
              let session = activeSession,
              session.id == sessionID,
              (ActionButtonCaptureSource.isActionButton(session.source)
                || (session.kind == .keyboardDictation && keyboardSessionKeeper.isRecordingSegment
                    && keyboardMicActivity.hasActivity(sessionID: keyboardMicSession.id))),
              liveActivityMeterTask == nil,
              let samples = liveActivityWaveformSampler.sample(level, at: ProcessInfo.processInfo.systemUptime)
        else { return }
        let generation = liveActivityMeterGeneration
        // At most one ActivityKit update in flight. Skip intermediate envelopes
        // if the system is slow instead of queueing updates behind the recorder.
        let micSessionID = session.source == "keyboard" && keyboardSessionKeeper.isRecordingSegment
            ? keyboardMicSession.id : nil
        liveActivityMeterTask = Task { [weak self, liveActivityController, keyboardMicActivity] in
            if let micSessionID, keyboardMicActivity.hasActivity(sessionID: micSessionID) {
                await keyboardMicActivity.updateWaveform(samples, sessionID: micSessionID)
            } else {
                await liveActivityController.updateWaveform(samples, sessionID: sessionID)
            }
            guard let self, self.liveActivityMeterGeneration == generation else { return }
            self.liveActivityMeterTask = nil
        }
    }

    private func stopMetering() {
        liveActivityMeterTask?.cancel()
        liveActivityMeterTask = nil
        liveActivityMeterGeneration = UUID()
        liveActivityWaveformSampler = MuesliLiveActivityWaveformSampler()
        meteringTask?.cancel()
        meteringTask = nil
        inputLevel = 0
        onboardingTestInputLevel = 0
    }

    private func startSharedEventObservation() {
        sharedEventObservationTask?.cancel()
        let events = eventBus.events()
        sharedEventObservationTask = Task { @MainActor [weak self] in
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                switch event {
                case .commandChanged:
                    await self.processPendingKeyboardCommand()
                case .modelSelectionRequested:
                    self.processPendingKeyboardModelSelection()
                case .resultChanged:
                    self.requestHistoryRefresh()
                    // A keyboard result saved after the foreground check
                    // would otherwise wait for the next upload trigger.
                    if (try? self.store.hasTextRecordsNeedingSync()) == true {
                        self.scheduleICloudSyncAfterLocalChange(reason: "keyboard_result")
                    }
                case .readinessProbe:
                    self.readinessPublisher.beat()
                case .handoffStatusChanged, .runtimeStatusChanged, .liveTranscriptChanged,
                     .modelCatalogChanged, .ownershipChanged, .typingSettingsChanged,
                     .readinessChanged:
                    continue
                }
            }
        }
    }

    private func processPendingKeyboardCommand() async {
        guard !keyboardCommandProcessingInProgress else { return }
        keyboardCommandProcessingInProgress = true
        defer { keyboardCommandProcessingInProgress = false }

        guard let command = try? store.pendingCommand() else { return }
        guard !rejectConflictingKeyboardCommand(
            requestID: command.requestID,
            action: command.action
        ) else {
            try? store.clearPendingCommand(ifMatching: command)
            return
        }
        if KeyboardCommandArbitration.shouldDeferUntilRecorderStarts(
            action: command.action,
            activeRequestMatches: activeRequest?.id == command.requestID,
            hasActiveSession: activeSession != nil,
            isRecording: isRecording
        ) {
            // Recorder startup is still awaiting permission or audio setup. Keep
            // the durable command in SQLite and consume it after startup settles.
            return
        }
        switch command.action {
        case .start:
            break
        case .stop:
            saveKeyboardHandoff(
                requestID: command.requestID,
                phase: .stopAcknowledged,
                message: "Stopping"
            )
            stopRecording(requestID: command.requestID)
            try? store.clearPendingCommand(ifMatching: command)
            return
        case .cancel:
            saveKeyboardHandoff(
                requestID: command.requestID,
                phase: .cancelled,
                message: "Cancelled"
            )
            cancelRecording(requestID: command.requestID, source: .keyboardCommand)
            try? store.clearPendingCommand(ifMatching: command)
            return
        }

        let pendingRequest = try? store.pendingRequest()
        let request = pendingRequest?.id == command.requestID
            ? pendingRequest!
            : DictationRequest(id: command.requestID)

        if refreshActiveKeyboardRequestIfNeeded(request) {
            return
        }

        guard !isRecording, !hasMeetingRecordingInProgress, statusText != "Transcribing" else {
            saveKeyboardHandoff(
                requestID: command.requestID,
                phase: .failed,
                message: "Muesli is busy"
            )
            try? store.saveStatus(.init(
                requestID: command.requestID,
                phase: .failed,
                message: "Muesli is busy"
            ))
            try? store.clearPendingCommand(ifMatching: command)
            return
        }

        guard !keyboardMicSession.isPaused else {
            saveKeyboardHandoff(requestID: request.id, phase: .failed, message: "Mic is off. Tap Start to reopen Muesli.")
            try? store.saveStatus(.init(requestID: request.id, phase: .failed, message: "Mic is off"))
            try? store.clearPendingCommand(ifMatching: command)
            return
        }
        startRecording(for: request, source: "keyboard")
        try? store.clearPendingCommand(ifMatching: command)
    }

    private func publishKeyboardSessionReadyIfAvailable() {
        guard MuesliPreferences.keyboardSessionModeEnabled, canStartKeyboardRequestsInBackground else { return }
        saveKeyboardRuntimeStatus(
            isActive: true,
            activeRequestID: nil,
            phase: .idle,
            message: "Keyboard session ready",
            supportsBackgroundStart: true,
            coalescingUnchanged: true
        )
    }

    @discardableResult
    private func ensureKeyboardSessionKeeperRunning(publishReady: Bool = true) async -> Bool {
        guard MuesliPreferences.keyboardSessionModeEnabled, !keyboardMicSession.isPaused, isKeyboardSessionArmed else { return false }
        let generation = keyboardMicSession.generation
        if keyboardSessionKeeper.canAcceptStartCommand {
            if publishReady, !isRecording, !hasMeetingRecordingInProgress, activeRequest == nil {
                publishKeyboardSessionReadyIfAvailable()
            }
            return true
        }
        guard !isRecording, !hasMeetingRecordingInProgress else { return false }
        if keyboardSessionKeeper.isRunning {
            let becameReady = await keyboardSessionKeeper.waitUntilCanAcceptStartCommand(timeout: 0.75)
            guard generation == keyboardMicSession.generation else { return false }
            if becameReady {
                if publishReady, activeRequest == nil {
                    publishKeyboardSessionReadyIfAvailable()
                }
                return true
            }
            keyboardSessionKeeper.stop(deactivateSession: false)
        }

        guard generation == keyboardMicSession.generation else { return false }
        transitionKeyboardSession(.resumeRequested)
        do {
            try await keyboardSessionKeeper.start()
            guard generation == keyboardMicSession.generation, !abortKeyboardSessionStartIfModeDisabled() else {
                if keyboardMicSession.isPaused { keyboardSessionKeeper.stop(deactivateSession: !hasMeetingRecordingInProgress) }
                return false
            }
            guard await keyboardSessionKeeper.waitUntilCanAcceptStartCommand() else {
                throw AudioRecorder.RecordingError.startFailed(stage: "keyboard session input")
            }
            guard generation == keyboardMicSession.generation, !abortKeyboardSessionStartIfModeDisabled() else {
                if keyboardMicSession.isPaused { keyboardSessionKeeper.stop(deactivateSession: !hasMeetingRecordingInProgress) }
                return false
            }
            keyboardSessionRetryTask?.cancel()
            keyboardSessionRetryTask = nil
            keyboardSessionRetryAttempt = 0
            transitionKeyboardSession(.startSucceeded)
            if publishReady, activeRequest == nil {
                saveKeyboardRuntimeStatus(
                    isActive: true,
                    activeRequestID: nil,
                    phase: .idle,
                    message: "Keyboard session ready",
                    supportsBackgroundStart: true
                )
            }
            return true
        } catch {
            guard generation == keyboardMicSession.generation else { return false }
            let isRecoverable = isRecoverableKeyboardSessionError(error)
            if isRecoverable {
                transitionKeyboardSession(.retryScheduled(message: Self.keyboardSessionRetryMessage))
                scheduleKeyboardSessionRetry()
            } else {
                keyboardSessionRetryAttempt = 0
                transitionKeyboardSession(.startFailed(message: error.localizedDescription, recoverable: false))
            }
            saveKeyboardRuntimeStatus(
                isActive: false,
                activeRequestID: nil,
                phase: .failed,
                message: isRecoverable ? Self.keyboardSessionRetryMessage : error.localizedDescription
            )
            return false
        }
    }

    private func saveKeyboardRuntimeStatus(
        isActive: Bool,
        activeRequestID: UUID?,
        phase: DictationPhase,
        message: String?,
        supportsBackgroundStart: Bool = false,
        inputLevel: Double? = nil,
        coalescingUnchanged: Bool = false
    ) {
        if let sessionID = keyboardMicSession.id {
            keyboardMicActivity.update(
                sessionID: sessionID,
                isRecording: isRecording && activeSession?.source == "keyboard",
                isReady: keyboardSessionKeeper.canAcceptStartCommand
            )
        }
        publishReadiness()
        let status = keyboardRuntimeStatus(
            isActive: isActive,
            activeRequestID: activeRequestID,
            phase: phase,
            message: message,
            supportsBackgroundStart: supportsBackgroundStart,
            inputLevel: inputLevel
        )

        let now = Date()
        if coalescingUnchanged, !keyboardRuntimeStatusPublishPolicy.shouldPublish(status, now: now) {
            return
        }
        keyboardRuntimeStatusPublishPolicy.notePublished(status, now: now)
        // Lifecycle writes stay ordered behind any queued waveform samples so a
        // stale recording level cannot overwrite a later terminal phase.
        let saved = keyboardRuntimeStatusQueue.sync {
            (try? store.saveKeyboardRuntimeStatus(status)) != nil
        }
        // Only a status that reached the database counts, so a failed write is retried on the next buffer.
        if saved {
            keyboardRuntimeStatusPublishPolicy.notePublished(status, now: now)
        } else {
            keyboardRuntimeStatusPublishPolicy.invalidate()
        }
    }

    private func keyboardRuntimeStatus(
        isActive: Bool,
        activeRequestID: UUID?,
        phase: DictationPhase,
        message: String?,
        supportsBackgroundStart: Bool,
        inputLevel: Double?
    ) -> KeyboardRuntimeStatus {
        let runtimeInputLevel = inputLevel ?? (phase == .recording ? self.inputLevel : 0)
        let canAcceptStartCommand = isActive
            && supportsBackgroundStart
            && activeRequestID == nil
            && phase == .idle
        return KeyboardRuntimeStatus(
            isActive: isActive,
            activeRequestID: activeRequestID,
            phase: phase,
            message: message,
            supportsBackgroundStart: supportsBackgroundStart,
            canAcceptStartCommand: canAcceptStartCommand,
            inputLevel: runtimeInputLevel,
            rewriteAvailable: MuesliPreferences.isVoiceRewriteConfigured,
            remoteProcessingEnabled: MuesliPreferences.isRemoteProcessingActive
        )
    }

    private func publishKeyboardRuntimeLevel(_ level: Double, requestID: UUID) {
        guard activeRequest?.id == requestID, isRecording else { return }
        guard let publishedLevel = keyboardWaveformLevelThrottle.valueToPublish(level) else { return }
        let status = keyboardRuntimeStatus(
            isActive: true,
            activeRequestID: requestID,
            phase: .recording,
            message: "Listening",
            supportsBackgroundStart: false,
            inputLevel: publishedLevel
        )
        let store = store
        keyboardRuntimeStatusPublishPolicy.invalidate()
        keyboardRuntimeStatusQueue.async {
            try? store.saveKeyboardRuntimeStatus(status)
        }
    }

    private func saveKeyboardHandoff(
        requestID: UUID,
        phase: KeyboardHandoffPhase,
        message: String? = nil
    ) {
        let previous = try? store.keyboardHandoffState()
        let state: KeyboardHandoffState
        if let previous, previous.requestID == requestID {
            state = previous.advanced(to: phase, message: message)
        } else {
            state = KeyboardHandoffState(requestID: requestID, phase: phase, message: message)
        }
        try? store.saveKeyboardHandoffState(state)
        // Progress updates rewrite the same phase many times a second; the log keeps the transitions only.
        if previous?.requestID != requestID || previous?.phase != phase {
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.handoffSaved(request: requestID, phase: phase.rawValue))
        }
    }

    private func saveKeyboardLiveTranscript(text: String, isFinal: Bool) {
        guard isKeyboardHandoffActive, let requestID = activeRequest?.id else { return }
        if ActionButtonCaptureSource.isActionButton(activeSession?.source) {
            clearKeyboardLiveTranscript()
            return
        }

        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            clearKeyboardLiveTranscript()
            return
        }

        try? store.saveKeyboardLiveTranscript(.init(
            requestID: requestID,
            text: cleanedText,
            isFinal: isFinal
        ))
    }

    private func clearKeyboardLiveTranscript() {
        try? store.clearKeyboardLiveTranscript()
    }

    func copyPendingDictationIfActive() {
        guard UIApplication.shared.applicationState == .active,
              let requestID = pendingDictationCopyRequestID else { return }
        pendingDictationCopyRequestID = nil
        guard let result = try? store.completedResult(for: requestID), !result.text.isEmpty else {
            clipboardStatusText = "Transcript unavailable"
            return
        }
        if copyTranscriptToPasteboard(result.text) {
            let currentHandoff = try? store.keyboardHandoffState()
            if currentHandoff?.requestID == requestID {
                saveKeyboardHandoff(requestID: requestID, phase: .inserted, message: "Copied to clipboard")
            }
            clipboardStatusText = "Copied — return to your app and paste"
            showsDictationCopyConfirmation = true
            if let session = try? store.recordingSession(requestID: requestID) {
                Task { await liveActivityController.end(phase: "Copied", detail: "Ready to paste", session: session, dismissal: .immediate) }
            }
        } else {
            clipboardStatusText = "Couldn't copy. Try Copy on the saved note."
        }
    }

    private func copyTranscriptToPasteboard(_ text: String) -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        let pasteboard = UIPasteboard.general
        let previousCount = pasteboard.changeCount
        pasteboard.string = text
        return pasteboard.changeCount != previousCount
    }

    /// The text to deliver for a finished keyboard transcription. For a voice rewrite request the
    /// transcript is the spoken instruction: it is applied to the request's text, and a failure
    /// throws so the instruction is never inserted into the field.
    private func finalDeliveryText(
        for request: DictationRequest,
        transcript: String
    ) async throws -> (text: String, rewrite: RewriteContext?) {
        guard request.rewrite != nil else { return (transcript, nil) }
        saveKeyboardHandoff(requestID: request.id, phase: .transcribingStarted, message: "Rewriting")
        AppTelemetry.signal("voice_rewrite_started")
        do {
            let text = try await voiceRewriteService.finalText(
                rewriteOriginal: request.rewrite?.original,
                transcript: transcript
            )
            AppTelemetry.signal("voice_rewrite_finished")
            return (text, request.rewrite)
        } catch {
            AppTelemetry.signal("voice_rewrite_failed")
            throw error
        }
    }

    /// Uses an explicit time for deterministic tests; otherwise evaluates freshness
    /// after the store reads so their latency cannot keep an expired status fresh.
    func deliverKeyboardTranscript(_ text: String, requestID: UUID, now: Date? = nil) {
        let extensionStatus = try? store.keyboardExtensionStatus()
        let session = try? store.recordingSession(requestID: requestID)
        let copiesActionButtonText = ActionButtonCaptureSource.isActionButton(session?.source)
        let now = now ?? .now
        let heartbeatAge = extensionStatus.map { now.timeIntervalSince($0.lastSeenAt) }
        let delivery = KeyboardDeliveryPolicy.decide(extensionStatus.map {
            KeyboardExtensionPresence(
                hasOpenAccess: $0.hasOpenAccess,
                isVisible: $0.isVisible,
                lastSeenAge: now.timeIntervalSince($0.lastSeenAt)
            )
        })
        let keyboardCanInsertDirectly = delivery.canInsertDirectly

        if keyboardCanInsertDirectly {
            // Shortcuts copies the returned result in the background. Copy here
            // as well when foreground access is available; insertion never
            // consumes the result pickup used by the shortcut.
            if copiesActionButtonText { _ = copyTranscriptToPasteboard(text) }
            try? store.saveKeyboardLiveTranscript(.init(
                requestID: requestID,
                text: text,
                isFinal: true
            ))
            saveKeyboardHandoff(
                requestID: requestID,
                phase: .resultReady,
                message: "Ready to insert"
            )
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.deliveryOutcome(
                request: requestID, route: .insertDirect, reason: delivery.reason, heartbeatAge: heartbeatAge
            ))
        } else {
            let didCopy = copyTranscriptToPasteboard(text)
            clearKeyboardLiveTranscript()
            saveKeyboardHandoff(
                requestID: requestID,
                phase: didCopy ? .inserted : .copyRequired,
                message: didCopy ? "Copied to clipboard" : "Open Muesli to copy"
            )
            KeyboardDiagnosticsLog.record("dictation.delivery", [
                "destination": didCopy ? "clipboard" : "foregroundCopyRequired"
            ])
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.deliveryOutcome(
                request: requestID, route: didCopy ? .copied : .copyRequired, reason: delivery.reason, heartbeatAge: heartbeatAge
            ))
        }
    }

    private func scheduleKeyboardSessionRetry(attempt: Int? = nil) {
        guard MuesliPreferences.keyboardSessionModeEnabled, !keyboardMicSession.isPaused else { return }
        let retryAttempt = attempt ?? (keyboardSessionRetryAttempt + 1)
        guard retryAttempt <= Self.keyboardSessionMaxRetryAttempts else {
            keyboardSessionRetryTask?.cancel()
            keyboardSessionRetryTask = nil
            keyboardSessionRetryAttempt = 0
            transitionKeyboardSession(.startFailed(message: Self.keyboardSessionUnavailableMessage, recoverable: false))
            saveKeyboardRuntimeStatus(
                isActive: false,
                activeRequestID: nil,
                phase: .failed,
                message: Self.keyboardSessionUnavailableMessage
            )
            return
        }

        keyboardSessionRetryAttempt = retryAttempt
        let delay = Self.keyboardSessionRetryBaseDelaySeconds * pow(2, Double(retryAttempt - 1))
        keyboardSessionRetryTask?.cancel()
        keyboardSessionRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  MuesliPreferences.keyboardSessionModeEnabled,
                  !self.keyboardMicSession.isPaused,
                  !self.keyboardSessionKeeper.canAcceptStartCommand
            else { return }

            guard !self.keyboardSessionState.isWorkflowActive,
                  !self.isRecording,
                  !self.hasMeetingRecordingInProgress,
                  self.activeRequest == nil
            else {
                self.scheduleKeyboardSessionRetry(attempt: retryAttempt)
                return
            }

            await self.startKeyboardSessionMode()
        }
    }

    private func resumeKeyboardSessionKeeperIfNeeded() {
        guard MuesliPreferences.keyboardSessionModeEnabled,
              !keyboardMicSession.isPaused,
              isKeyboardSessionArmed,
              !isRecording,
              !hasMeetingRecordingInProgress
        else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureKeyboardSessionKeeperRunning()
        }
    }

    private func beginTranscriptionBackgroundTask() -> UIBackgroundTaskIdentifier {
        endTranscriptionBackgroundTask()
        transcriptionBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MuesliTranscription") { [weak self] in
            Task { @MainActor in
                self?.handleTranscriptionBackgroundTaskExpiration()
            }
        }
        KeyboardDiagnosticsLog.record(DiagnosticsEvents.backgroundTask(
            request: activeRequest?.id,
            state: transcriptionBackgroundTask == .invalid ? .denied : .begin,
            remaining: UIApplication.shared.backgroundTimeRemaining
        ))
        return transcriptionBackgroundTask
    }

    private func handleTranscriptionBackgroundTaskExpiration() {
        // The OS is about to suspend the app. A dictation still transcribing at this point is the usual way one is lost.
        KeyboardDiagnosticsLog.record(DiagnosticsEvents.backgroundTask(
            request: activeRequest?.id, state: .expired, remaining: UIApplication.shared.backgroundTimeRemaining
        ))
        defer { endTranscriptionBackgroundTask() }
        guard case .transcribing(let sessionID) = meetingLifecycleState.phase,
              let operationID = meetingLifecycleRunner?.id
        else { return }

        meetingLifecycleRunner?.finalizationTask?.cancel()
        let recovered: RecordingSession?
        do {
            recovered = try store.transitionMeetingSession(
                id: sessionID,
                expectedPhases: [.transcribing],
                expectedOperationID: operationID,
                update: { session in
                    session.phase = .transcriptionQueued
                    session.errorMessage = "Processing paused in the background. Tap Transcribe to continue."
                    session.meetingOperationID = nil
                }
            )
        } catch {
            recovered = nil
        }
        cleanupMeetingChunks(cancelTasks: true)
        finishMeetingLifecycle(sessionID: sessionID)
        meetingStatusText = recovered?.errorMessage ?? "Processing paused"
        requestHistoryRefresh()
        AppTelemetry.signal("meeting_transcription_deferred", parameters: [
            "reason": "background_time_expired",
        ])
    }

    private func endTranscriptionBackgroundTask(matching taskID: UIBackgroundTaskIdentifier? = nil) {
        guard taskID == nil || taskID == transcriptionBackgroundTask,
              transcriptionBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transcriptionBackgroundTask)
        transcriptionBackgroundTask = .invalid
        KeyboardDiagnosticsLog.record(DiagnosticsEvents.backgroundTask(
            request: activeRequest?.id, state: .end, remaining: UIApplication.shared.backgroundTimeRemaining
        ))
    }

    private func cancelRecording(requestID: UUID, source: DictationCancelSource) {
        lastDictationCancel = (requestID, source)
        KeyboardDiagnosticsLog.record(DiagnosticsEvents.cancelled(
            request: requestID, by: source, stage: currentDictationStage(for: requestID)
        ))
        guard activeRequest?.id == requestID else {
            if let pendingRequest = try? store.pendingRequest(), pendingRequest.id == requestID {
                try? store.clearPendingRequest(matching: requestID)
            }
            clearPersistentKeyboardSessionRoute(for: requestID)
            if activeRequest == nil {
                try? store.saveStatus(.idle)
                saveKeyboardRuntimeStatus(
                    isActive: canStartKeyboardRequestsInBackground,
                    activeRequestID: nil,
                    phase: .idle,
                    message: isKeyboardSessionArmed ? "Keyboard session ready" : "Ready",
                    supportsBackgroundStart: canStartKeyboardRequestsInBackground
                )
            }
            saveKeyboardHandoff(requestID: requestID, phase: .cancelled, message: "Cancelled")
            return
        }
        if recordingStartupInProgress && activeSession == nil {
            // The startup task observes ownership loss before its next attempt.
            saveKeyboardHandoff(requestID: requestID, phase: .cancelled, message: "Cancelled")
            activeRequest = nil
            return
        }
        if let session = activeSession {
            guard transitionVoiceNoteLifecycle(.cancelRequested(session.id)) else { return }
        } else {
            guard isRecording else { return }
        }
        isRecording = false
        let usesPersistentKeyboardSession = usesPersistentKeyboardSession(for: requestID)
        stopMetering()
        stopRecordingTimer()
        if usesPersistentKeyboardSession {
            keyboardSessionKeeper.cancelSegment()
        } else {
            _ = try? recorder.stop()
            cleanupRealtimeDictationRecorder()
        }
        if var session = activeSession {
            stopVoiceNoteRecordingTasks(sessionID: session.id)
            session.phase = .cancelled
            session.endedAt = .now
            discardAudio(for: &session)
            try? store.saveSession(session)
            if session.longFormThresholdSeconds != nil {
                Task {
                    try? await voiceNoteCheckpointStore.delete(sessionID: session.id)
                }
            }
            finishVoiceNoteLifecycle(sessionID: session.id)
            if let index = recordingSessions.firstIndex(where: { $0.id == session.id }) {
                recordingSessions[index] = session
            }
            do {
                Task {
                    await liveActivityController.end(
                        phase: "Cancelled",
                        detail: "Recording cancelled",
                        session: session
                    )
                }
            }
        }
        clearPersistentKeyboardSessionRoute(for: requestID)
        activeRequest = nil
        activeSession = nil
        resumeKeyboardSessionKeeperIfNeeded()
        saveKeyboardRuntimeStatus(
            isActive: canStartKeyboardRequestsInBackground,
            activeRequestID: nil,
            phase: .idle,
            message: isKeyboardSessionArmed ? "Keyboard session ready" : "Ready",
            supportsBackgroundStart: canStartKeyboardRequestsInBackground
        )
        transitionKeyboardSession(.requestFinished)
        statusText = "Ready"
        try? store.clearPendingCommand(matching: requestID)
        try? store.clearPendingRequest(matching: requestID)
        try? store.saveStatus(.idle)
        saveKeyboardHandoff(requestID: requestID, phase: .cancelled, message: "Cancelled")
        clearKeyboardLiveTranscript()
    }

    // MARK: Stop-to-save diagnostics

    /// Where a request is in its life, for the `dictation.cancelled` event.
    private func currentDictationStage(for requestID: UUID) -> DictationStage {
        guard activeRequest?.id == requestID else { return .requested }
        if recordingStartupInProgress && activeSession == nil { return .startup }
        if isRecording { return .recording }
        if statusText == "Transcribing" || voiceNoteLifecycleState.isWorkActive { return .transcribing }
        return .requested
    }

    private func cancelDetail(for requestID: UUID) -> [String: String] {
        let source = lastDictationCancel.flatMap { $0.request == requestID ? $0.source : nil } ?? .unknown
        return ["cancel_by": source.rawValue]
    }

    /// The task found it no longer owns the request: a cancel took it, or something newer did.
    private func finishLifecycleLost(_ trace: DictationExitTrace) {
        if let cancel = lastDictationCancel, cancel.request == trace.requestID {
            trace.finish(.cancelled, detail: ["cancel_by": cancel.source.rawValue])
        } else {
            trace.finish(.superseded)
        }
    }

    private func finishFailedDictation(
        _ trace: DictationExitTrace,
        error: Error,
        failure: VoiceNoteTranscriptionFailureReason,
        startedAt: ContinuousClock.Instant?
    ) {
        if error is CancellationError {
            let known = lastDictationCancel?.request == trace.requestID
            trace.finish(.cancelled, detail: known ? cancelDetail(for: trace.requestID) : ["cancel_by": DictationCancelSource.taskCancelled.rawValue])
            return
        }
        let nsError = error as NSError
        let code = FailureCode(rawValue: failure.rawValue) ?? .unknown
        if trace.lastStage == .transcribing {
            KeyboardDiagnosticsLog.record(DiagnosticsEvents.transcriptionFailed(
                request: trace.requestID,
                model: engine.identifier,
                durationMs: Self.milliseconds(since: startedAt),
                failure: code,
                domain: nsError.domain,
                code: nsError.code
            ))
        }
        trace.finish(.failed, detail: ["failure": code.rawValue, "domain": nsError.domain, "code": String(nsError.code)])
    }

    private static func milliseconds(since start: ContinuousClock.Instant?) -> Int {
        guard let start else { return 0 }
        return Int((ContinuousClock.now - start).totalSeconds * 1_000)
    }

    private func isRecordingSessionCancelled(requestID: UUID) -> Bool {
        if activeSession?.requestID == requestID, activeSession?.phase == .cancelled {
            return true
        }

        do {
            guard let session = try store.recordingSession(requestID: requestID) else { return false }
            return session.phase == .cancelled
        } catch {
            return false
        }
    }

    private func cleanupRealtimeDictationRecorder() {
        realtimeDictationRecorder?.cancel()
        realtimeDictationRecorder = nil
        abandonRealtimeDictationStream()
        if let realtimeDictationChunksDirectory {
            try? FileManager.default.removeItem(at: realtimeDictationChunksDirectory)
        }
        realtimeDictationChunksDirectory = nil
        realtimeDictationCommittedText = ""
        liveDictationTranscript = ""
    }
}

private enum TranscriptionModelRemovalError: LocalizedError {
    case modelInUse

    var errorDescription: String? {
        "Finish active recording, transcription, or model preparation before removing a model."
    }
}

private actor OfflineTranscriptionProgressTracker {
    private var lastProgressAt = Date()

    func record(_ update: TranscriptionProgressUpdate) {
        lastProgressAt = update.updatedAt
    }

    func hasNoProgress(for timeout: TimeInterval, now: Date = .now) -> Bool {
        now.timeIntervalSince(lastProgressAt) >= timeout
    }
}

enum OfflineTranscriptionJobOutcome<Output: Sendable>: Sendable {
    case completed(Output)
    case timedOut
}

private enum VoiceNoteRetryError: LocalizedError {
    case timeout

    var errorDescription: String? {
        switch self {
        case .timeout:
            "Transcription stalled. Open Muesli to try again."
        }
    }
}

private enum VoiceNoteCaptureFailure: LocalizedError {
    case writer(CheckpointingAudioWriterFailure)
    case missingDurableCheckpoint
    case invalidLifecycleTransition

    var failureReason: VoiceNoteTranscriptionFailureReason {
        switch self {
        case .writer, .missingDurableCheckpoint:
            .checkpointFailure
        case .invalidLifecycleTransition:
            .unknown
        }
    }

    var errorDescription: String? {
        switch self {
        case .writer:
            "Audio could not be finalized reliably. Your recoverable audio was kept."
        case .missingDurableCheckpoint:
            "No durable audio checkpoint was available. Any recoverable audio was kept."
        case .invalidLifecycleTransition:
            "Voice note processing stopped because its lifecycle changed unexpectedly."
        }
    }
}

final class OfflineTranscriptionJobControl<Output: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OfflineTranscriptionJobOutcome<Output>, Error>?
    private var pendingCompletion: Result<OfflineTranscriptionJobOutcome<Output>, Error>?
    private var transcriptionTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var didFinish = false

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didFinish
    }

    func setContinuation(_ continuation: CheckedContinuation<OfflineTranscriptionJobOutcome<Output>, Error>) {
        lock.lock()
        let pendingCompletion = pendingCompletion
        if pendingCompletion == nil {
            self.continuation = continuation
        }
        lock.unlock()

        if let pendingCompletion {
            continuation.resume(with: pendingCompletion)
        }
    }

    func setTranscriptionTask(_ task: Task<Void, Never>) {
        lock.lock()
        if didFinish {
            lock.unlock()
            task.cancel()
        } else {
            transcriptionTask = task
            lock.unlock()
        }
    }

    func setWatchdogTask(_ task: Task<Void, Never>) {
        lock.lock()
        if didFinish {
            lock.unlock()
            task.cancel()
        } else {
            watchdogTask = task
            lock.unlock()
        }
    }

    func resume(returning outcome: OfflineTranscriptionJobOutcome<Output>) {
        finish(.success(outcome), cancelTranscription: false)
    }

    func resume(throwing error: Error) {
        finish(.failure(error), cancelTranscription: false)
    }

    func claimTimeout() -> Bool {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return false
        }
        didFinish = true
        let transcriptionTask = transcriptionTask
        self.transcriptionTask = nil
        let watchdogTask = watchdogTask
        self.watchdogTask = nil
        lock.unlock()

        watchdogTask?.cancel()
        transcriptionTask?.cancel()
        return true
    }

    func completeTimeout() {
        completeClaimedFinish(.success(.timedOut))
    }

    func cancel() {
        finish(.failure(CancellationError()), cancelTranscription: true)
    }

    private func completeClaimedFinish(_ result: Result<OfflineTranscriptionJobOutcome<Output>, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        if continuation == nil {
            pendingCompletion = result
        }
        lock.unlock()

        continuation?.resume(with: result)
    }

    private func finish(
        _ result: Result<OfflineTranscriptionJobOutcome<Output>, Error>,
        cancelTranscription: Bool
    ) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil {
            pendingCompletion = result
        }
        let transcriptionTask = transcriptionTask
        self.transcriptionTask = nil
        let watchdogTask = watchdogTask
        self.watchdogTask = nil
        lock.unlock()

        watchdogTask?.cancel()
        if cancelTranscription {
            transcriptionTask?.cancel()
        }
        continuation?.resume(with: result)
    }
}

extension DictationCoordinator: ModelBackgroundDownloadServiceDelegate {
    func modelBackgroundDownloadDidUpdate(model: LocalTranscriptionModel, progress: Double, detail: String, transfer: ModelDownloadProgressSnapshot?) {
        if model == .parakeetRealtimeEou120m, isLivePreviewModelDownloading {
            livePreviewDownloadProgress = progress
        }
        guard selectedTranscriptionModel == model else { return }
        modelPreparation = ModelPreparationState(
            phase: .downloading,
            progress: progress,
            status: "Downloading \(model.shortName)",
            detail: detail,
            transfer: transfer
        )
    }

    func modelBackgroundDownloadDidFinish(model: LocalTranscriptionModel) {
        if model == .parakeetRealtimeEou120m, isLivePreviewModelDownloading { finishLivePreviewDownload() }
        refreshDownloadedModels()
        publishKeyboardModelCatalog()
        guard selectedTranscriptionModel == model else { return }
        modelPreparation = ModelPreparationState(
            phase: .preparing,
            progress: nil,
            status: "Optimizing for this \(DeviceKind.name)...",
            detail: "Download complete"
        )
        prepareDownloadedModelAfterBackgroundDownload(model)
    }

    func modelBackgroundDownloadDidFail(model: LocalTranscriptionModel, message: String) {
        if model == .parakeetRealtimeEou120m, isLivePreviewModelDownloading { finishLivePreviewDownload() }
        refreshDownloadedModels()
        publishKeyboardModelCatalog()
        guard selectedTranscriptionModel == model else { return }
        modelPreparationTask = nil
        modelPreparation = ModelPreparationState(
            phase: .failed,
            progress: nil,
            status: "Download paused",
            detail: message
        )
        AppTelemetry.failure(
            "model_prepare_failed",
            domain: .model,
            stage: "background_download",
            reason: "background_download_failed",
            parameters: ["engine": model.engineIdentifier]
        )
    }
}

private struct SendableAudioBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

private final class RealtimeAudioBufferPipe: @unchecked Sendable {
    let stream: AsyncStream<SendableAudioBuffer>
    private let lock = NSLock()
    private var continuation: AsyncStream<SendableAudioBuffer>.Continuation?

    init() {
        var streamContinuation: AsyncStream<SendableAudioBuffer>.Continuation?
        stream = AsyncStream<SendableAudioBuffer> { continuation in
            streamContinuation = continuation
        }
        continuation = streamContinuation
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let continuation = continuation
        lock.unlock()
        continuation?.yield(SendableAudioBuffer(buffer: buffer))
    }

    func finish() {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }
}
