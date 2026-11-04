import Foundation

enum MuesliPreferences {
    static let appearanceModeKey = "muesli.appearance.mode"
    static let accentThemeKey = "muesli.appearance.accent"
    static let liveActivitiesForDictationsKey = "muesli.liveActivities.dictations"
    static let liveActivitiesForMeetingsKey = "muesli.liveActivities.meetings"
    static let liveActivitiesForKeyboardMicKey = "muesli.liveActivities.keyboardMic"

    static let keyboardSessionModeKey = "muesli.keyboardSession.enabled"
    static let keyboardMicAutoOffMinutesKey = "muesli.keyboardSession.autoOffMinutes"
    static let keyboardAutocorrectKey = "muesli.keyboard.autocorrect"
    static let keyboardLiveTypingKey = "muesli.keyboard.liveTyping"
    static let keyboardLayoutKey = "muesli.keyboard.layout"
    static let keyboardDictatePanelWhileRecordingKey = "muesli.keyboard.dictatePanelWhileRecording"
    static let retiredKeyboardSessionModeKey = "muesli.keyboardSession.keepReadyBetweenDictations"

    static func migrateKeyboardSessionPreference(in defaults: UserDefaults = .standard) {
        // The experimental build's choice is newer than the original stored value.
        if let choice = defaults.object(forKey: retiredKeyboardSessionModeKey) as? Bool {
            defaults.set(choice, forKey: keyboardSessionModeKey)
            defaults.removeObject(forKey: retiredKeyboardSessionModeKey)
        }
    }
    static let fillerWordRemovalKey = "muesli.transcription.fillerWordRemoval"
    static let customDictionaryKey = "muesli.transcription.customDictionary"
    static let transcriptionModelKey = "muesli.transcription.localModel"
    static let manuallyRemovedTranscriptionModelKey = "muesli.transcription.manuallyRemovedModel"
    static let keepDictationAudioRecordingsKey = "muesli.dictations.keepAudioRecordings"
    static let longVoiceNoteModeEnabledKey = "muesli.dictations.longVoiceNoteMode.enabled"
    static let longVoiceNoteThresholdSecondsKey = "muesli.dictations.longVoiceNoteMode.thresholdSeconds"
    static let keepMeetingAudioRecordingsKey = "muesli.meetings.keepAudioRecordings"
    static let recordingMicrophonePreferenceKey = "muesli.recording.microphonePreference"
    static let meetingSummariesEnabledKey = "muesli.meetings.summaries.enabled"
    static let meetingSummaryBackendKey = "muesli.meetings.summary.backend"
    static let openRouterModelKey = "muesli.meetings.summary.openRouter.model"
    static let openAIModelKey = "muesli.meetings.summary.openAI.model"
    static let anthropicModelKey = "muesli.meetings.summary.anthropic.model"
    static let chatGPTModelKey = "muesli.meetings.summary.chatGPT.model"
    static let customLLMBaseURLKey = "muesli.meetings.summary.customLLM.baseURL"
    static let customLLMModelKey = "muesli.meetings.summary.customLLM.model"
    static let remoteProcessingEnabledKey = "muesli.transcription.remoteProcessing.enabled"
    /// Opt-in diagnostics shipping to the user's own server. Off by default.
    static let diagnosticsShippingEnabledKey = "muesli.diagnostics.shipping.enabled"
    /// The host the user said they trust although it does not look private. A different host needs a new answer.
    static let diagnosticsAcknowledgedHostKey = "muesli.diagnostics.shipping.acknowledgedHost"
    /// Where diagnostics go when the user does not want the AI Services server. Empty means use that one.
    static let diagnosticsEndpointURLKey = "muesli.diagnostics.shipping.endpointURL"
    static let diagnosticsDeviceIDKey = "muesli.diagnostics.deviceID"
    static let meetingTemplateKey = "muesli.meetings.template"
    static let iCloudSyncEnabledKey = "muesli.sync.icloud.enabled"
    static let pinnedSectionsKey = "muesli.navigation.pinnedSections"
    static let actionButtonOnboardingCompletedKey = "muesli.actionButton.onboarding.completed"
    static let actionButtonSelectedModeKey = "muesli.actionButton.selectedMode"

    static var appearanceMode: MuesliAppearanceMode {
        MuesliAppearanceMode(
            rawValue: UserDefaults.standard.string(forKey: appearanceModeKey) ?? ""
        ) ?? .system
    }

    static var accentTheme: MuesliAccentTheme {
        MuesliAccentTheme.resolved(
            rawValue: UserDefaults.standard.string(forKey: accentThemeKey) ?? ""
        )
    }

    static var liveActivitiesForDictationsEnabled: Bool {
        bool(for: liveActivitiesForDictationsKey, defaultValue: true)
    }

    /// Off unless the user turns it on, including for people who had the card before this switch existed.
    static var liveActivitiesForKeyboardMicEnabled: Bool {
        bool(for: liveActivitiesForKeyboardMicKey, defaultValue: KeyboardMicCardPolicy.keyboardMicSwitchDefault)
    }

    static var liveActivitiesForMeetingsEnabled: Bool {
        bool(for: liveActivitiesForMeetingsKey, defaultValue: true)
    }

    /// Idle minutes before the keyboard mic turns itself off; 0 means never.
    static var keyboardMicAutoOffMinutes: Int {
        let stored = UserDefaults.standard.object(forKey: keyboardMicAutoOffMinutesKey) as? Int
        return KeyboardMicAutoOff.resolved(minutes: stored ?? KeyboardMicAutoOff.defaultMinutes)
    }

    /// Autocorrect on the Muesli keyboard. On until the user turns it off; the keyboard reads it from the shared
    /// store, which the coordinator fills from here.
    static var keyboardAutocorrectEnabled: Bool {
        bool(for: keyboardAutocorrectKey, defaultValue: true)
    }

    /// Dictated words appear in the field while you speak. On until the user turns it off; the keyboard reads it
    /// from the shared store, which the coordinator fills from here.
    static var keyboardLiveTypingEnabled: Bool {
        bool(for: keyboardLiveTypingKey, defaultValue: true)
    }

    /// Whether the Full keyboard switches to the Dictate panel while recording. Off until the user turns it on: the
    /// Type page stays. The keyboard reads it from the shared store, which the coordinator fills from here.
    static var keyboardDictatePanelWhileRecordingEnabled: Bool {
        bool(for: keyboardDictatePanelWhileRecordingKey, defaultValue: false)
    }

    /// Full or minimal keyboard. Full until the user picks Minimal; a stored value this build does not know is Full
    /// too. The keyboard reads it from the shared store, which the coordinator fills from here.
    static var keyboardLayout: KeyboardLayout { keyboardLayout(in: .standard) }

    static func keyboardLayout(in defaults: UserDefaults) -> KeyboardLayout {
        defaults.string(forKey: keyboardLayoutKey).flatMap(KeyboardLayout.init(rawValue:)) ?? .fallback
    }

    static var keyboardSessionModeEnabled: Bool {
        bool(for: keyboardSessionModeKey, defaultValue: true)
    }

    static var fillerWordRemovalEnabled: Bool {
        bool(for: fillerWordRemovalKey, defaultValue: true)
    }

    static var customDictionaryEnabled: Bool {
        bool(for: customDictionaryKey, defaultValue: true)
    }

    static var transcriptionModel: LocalTranscriptionModel {
        let model = LocalTranscriptionModel(
            rawValue: UserDefaults.standard.string(forKey: transcriptionModelKey) ?? ""
        ) ?? .defaultModel
        return model.isAvailable ? model : .defaultModel
    }

    static var manuallyRemovedTranscriptionModel: LocalTranscriptionModel? {
        LocalTranscriptionModel(
            rawValue: UserDefaults.standard.string(forKey: manuallyRemovedTranscriptionModelKey) ?? ""
        )
    }

    static var keepDictationAudioRecordingsEnabled: Bool {
        bool(for: keepDictationAudioRecordingsKey, defaultValue: false)
    }

    static var longVoiceNoteModeEnabled: Bool {
        bool(for: longVoiceNoteModeEnabledKey, defaultValue: true)
    }

    static var longVoiceNoteThresholdSeconds: Int {
        clampedLongVoiceNoteThreshold(
            UserDefaults.standard.object(forKey: longVoiceNoteThresholdSecondsKey) as? Int ?? 60
        )
    }

    static func clampedLongVoiceNoteThreshold(_ value: Int) -> Int {
        min(max(value, 30), 600)
    }

    static func longVoiceNoteThresholdLabel(_ value: Int) -> String {
        let seconds = clampedLongVoiceNoteThreshold(value)
        if seconds == 60 { return "1 min" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        if seconds > 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds) sec"
    }

    static var keepMeetingAudioRecordingsEnabled: Bool {
        bool(for: keepMeetingAudioRecordingsKey, defaultValue: false)
    }

    static var recordingMicrophonePreference: RecordingMicrophonePreference {
        RecordingMicrophonePreference(
            rawValue: UserDefaults.standard.string(forKey: recordingMicrophonePreferenceKey) ?? ""
        ) ?? .automatic
    }

    static var meetingSummariesEnabled: Bool {
        bool(for: meetingSummariesEnabledKey, defaultValue: false)
    }

    static var iCloudSyncEnabled: Bool {
        bool(for: iCloudSyncEnabledKey, defaultValue: false)
    }

    static var meetingSummaryBackend: MeetingSummaryBackend {
        MeetingSummaryBackend(
            rawValue: UserDefaults.standard.string(forKey: meetingSummaryBackendKey) ?? ""
        ) ?? .defaultBackend
    }

    static var meetingTemplate: MeetingTemplatePreset {
        MeetingTemplatePreset(
            rawValue: UserDefaults.standard.string(forKey: meetingTemplateKey) ?? ""
        ) ?? .general
    }

    static var openRouterModel: String {
        let value = UserDefaults.standard.string(forKey: openRouterModelKey) ?? ""
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return MeetingSummaryBackend.defaultOpenRouterModel }
        return trimmedValue
    }

    static var anthropicModel: String {
        let value = UserDefaults.standard.string(forKey: anthropicModelKey) ?? ""
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return MeetingSummaryBackend.defaultAnthropicModel }
        return trimmedValue
    }

    static var customLLMBaseURL: String {
        (UserDefaults.standard.string(forKey: customLLMBaseURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var customLLMModel: String {
        (UserDefaults.standard.string(forKey: customLLMModelKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Opt-in, off by default. Reads the stored choice only; `isRemoteProcessingActive` also needs an endpoint.
    static var remoteProcessingEnabled: Bool {
        bool(for: remoteProcessingEnabledKey, defaultValue: false)
    }

    static var diagnosticsShippingEnabled: Bool {
        bool(for: diagnosticsShippingEnabledKey, defaultValue: false)
    }

    static var diagnosticsEndpointURL: String {
        (UserDefaults.standard.string(forKey: diagnosticsEndpointURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var diagnosticsAcknowledgedHost: String? {
        let host = UserDefaults.standard.string(forKey: diagnosticsAcknowledgedHostKey) ?? ""
        return host.isEmpty ? nil : host
    }

    /// A random id for this install, made on first use. Not tied to the Apple ID, the device name or iCloud.
    static var diagnosticsDeviceID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: diagnosticsDeviceIDKey), UUID(uuidString: existing) != nil {
            return existing
        }
        return resetDiagnosticsDeviceID()
    }

    @discardableResult
    static func resetDiagnosticsDeviceID() -> String {
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: diagnosticsDeviceIDKey)
        return fresh
    }

    static var hasCustomLLMEndpoint: Bool {
        CustomLLMEndpoint.transcriptionsURL(from: customLLMBaseURL) != nil
    }

    /// The setting counts only while a Custom LLM endpoint is set and Custom LLM is the summary backend, where its
    /// checkbox lives; a choice left over from a removed endpoint or another backend is ignored.
    static var isRemoteProcessingActive: Bool {
        RemoteTranscriptionPolicy.isSettingActive(
            stored: remoteProcessingEnabled,
            endpointConfigured: hasCustomLLMEndpoint,
            summaryBackendIsCustomLLM: meetingSummaryBackend == .customLLM
        )
    }

    /// Voice rewrite (Quill) runs on the same provider as meeting summaries, so it is offered only when that
    /// provider is ready to answer: a server URL and model, an API key, or a ChatGPT sign-in.
    static var isVoiceRewriteConfigured: Bool {
        isProviderConfigured(meetingSummaryBackend)
    }

    /// The model the stored settings pick for a provider.
    static func model(for backend: MeetingSummaryBackend) -> String {
        switch backend {
        case .customLLM: customLLMModel
        case .openRouter: openRouterModel
        case .chatGPT: chatGPTModel
        case .openAI: storedModel(for: .openAI)
        case .anthropic: anthropicModel
        }
    }

    private static func storedModel(for backend: MeetingSummaryBackend) -> String {
        let value = UserDefaults.standard.string(forKey: backend.modelPreferenceKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? backend.defaultModel : value
    }

    static func isProviderConfigured(_ backend: MeetingSummaryBackend) -> Bool {
        switch backend {
        case .customLLM:
            CustomLLMEndpoint.chatCompletionsURL(from: customLLMBaseURL) != nil && !customLLMModel.isEmpty
        case .openRouter:
            !MeetingSummaryClient.storedOpenRouterAPIKey().isEmpty
        case .openAI, .anthropic:
            !MeetingSummaryClient.storedAPIKey(for: backend).isEmpty
        case .chatGPT:
            ChatGPTAuthManager.hasStoredSession
        }
    }

    static var chatGPTModel: String {
        let value = UserDefaults.standard.string(forKey: chatGPTModelKey) ?? ""
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedValue.isEmpty else { return MeetingSummaryBackend.defaultChatGPTModel }
        return trimmedValue
    }

    static func summaryModel(for backend: MeetingSummaryBackend) -> String {
        model(for: backend)
    }

    static func liveActivitiesEnabled(for kind: RecordingSessionKind) -> Bool {
        switch kind {
        case .quickDictation, .keyboardDictation:
            liveActivitiesForDictationsEnabled
        case .meeting:
            liveActivitiesForMeetingsEnabled
        }
    }

    private static func bool(for key: String, defaultValue: Bool) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }
}

enum MeetingSummaryBackend: String, CaseIterable, Identifiable {
    case openRouter = "openrouter"
    case chatGPT = "chatgpt"
    case openAI = "openai"
    case anthropic = "anthropic"
    case customLLM = "custom_llm"

    /// New installs start on the user's own server, so nothing points at a hosted provider until they pick one.
    /// A saved choice always wins.
    static let defaultBackend = MeetingSummaryBackend.customLLM
    static let defaultOpenRouterModel = "openrouter/free"
    static let defaultChatGPTModel = "gpt-6.1-sol"
    static let defaultOpenAIModel = "gpt-6.1-sol"
    static let defaultAnthropicModel = "claude-sonnet-5-5"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openRouter:
            "OpenRouter"
        case .chatGPT:
            "ChatGPT"
        case .openAI:
            "OpenAI API"
        case .anthropic:
            "Anthropic"
        case .customLLM:
            "Custom"
        }
    }

    /// Shown under the backend picker in Settings and onboarding: which hosted service receives meeting text.
    /// Custom LLM has its own line beside the server URL field.
    var cloudDestinationNote: String? {
        switch self {
        case .openRouter:
            "Meeting transcripts and your notes are sent to OpenRouter and the model provider you pick."
        case .chatGPT:
            "Meeting transcripts and your notes are sent to OpenAI through your ChatGPT account."
        case .openAI:
            "Meeting transcripts and your notes are sent to OpenAI."
        case .anthropic:
            "Meeting transcripts and your notes are sent to Anthropic."
        case .customLLM:
            nil
        }
    }

    /// What has to be set up before this provider can answer, for "Quill stays off until ...".
    var setupRequirement: String {
        switch self {
        case .openRouter: "an OpenRouter API key is set"
        case .chatGPT: "you sign in with ChatGPT"
        case .openAI: "an OpenAI API key is set"
        case .anthropic: "an Anthropic API key is set"
        case .customLLM: "a server URL and model are set"
        }
    }

    /// What Quill sends where, for the line under the provider picker. A hosted provider receives the text Quill
    /// is asked to rewrite; Custom has its own line beside the server URL.
    var quillDestinationNote: String? {
        switch self {
        case .openRouter:
            "Quill sends the text it rewrites to OpenRouter and the model provider you pick."
        case .chatGPT:
            "Quill sends the text it rewrites to OpenAI through your ChatGPT account."
        case .openAI:
            "Quill sends the text it rewrites to OpenAI."
        case .anthropic:
            "Quill sends the text it rewrites to Anthropic."
        case .customLLM:
            nil
        }
    }

    var modelPreferenceKey: String {
        switch self {
        case .chatGPT: MuesliPreferences.chatGPTModelKey
        case .openRouter: MuesliPreferences.openRouterModelKey
        case .openAI: MuesliPreferences.openAIModelKey
        case .anthropic: MuesliPreferences.anthropicModelKey
        case .customLLM: MuesliPreferences.customLLMModelKey
        }
    }

    /// A custom server's model names are the user's own: no presets, and they never go to telemetry.
    var presets: [SummaryModelPreset] {
        switch self {
        case .chatGPT: SummaryModelPreset.chatGPTModels
        case .openRouter: SummaryModelPreset.openRouterModels
        case .openAI: SummaryModelPreset.openAIModels
        case .anthropic: SummaryModelPreset.anthropicModels
        case .customLLM: []
        }
    }

    var defaultModel: String {
        switch self {
        case .openRouter:
            Self.defaultOpenRouterModel
        case .chatGPT:
            Self.defaultChatGPTModel
        case .openAI:
            Self.defaultOpenAIModel
        case .anthropic:
            Self.defaultAnthropicModel
        case .customLLM:
            ""
        }
    }
}

/// An OpenAI-compatible server the user runs or trusts, such as a home server reached over Tailscale.
enum CustomLLMEndpoint {
    private static let suffix = "/chat/completions"

    /// Accepts a base URL (`https://host/v1`) or a pasted full path, and returns the chat completions URL.
    /// Only https is accepted, so keys and transcripts never travel in the clear.
    static func chatCompletionsURL(from value: String) -> URL? {
        guard var components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty
        else { return nil }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix(suffix) { path += suffix }
        components.percentEncodedPath = path
        return components.url
    }
}

struct SummaryModelPreset: Identifiable, Hashable {
    let id: String
    let label: String

    // Aligned with macOS Models.swift; subscription and public API catalogs differ.
    static let chatGPTModels: [SummaryModelPreset] = [
        .init(id: "gpt-6.1-sol", label: "GPT-6.1 Sol"),
        .init(id: "gpt-6-astra", label: "GPT-6 Astra"),
        .init(id: "gpt-6-sol", label: "GPT-6 Sol"),
        .init(id: "gpt-6-luna", label: "GPT-6 Luna"),
    ]
    static let openAIModels = chatGPTModels + [.init(id: "chat-latest", label: "Chat Latest")]

    static let anthropicModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5 (default)"),
        SummaryModelPreset(id: "claude-haiku-5-5", label: "Claude Haiku 5.5 (fastest)"),
        SummaryModelPreset(id: "claude-opus-5-5", label: "Claude Opus 5.5"),
        SummaryModelPreset(id: "claude-fable-5-1", label: "Claude Fable 5.1"),
    ]

    static let openRouterModels: [SummaryModelPreset] = [
        .init(id: "openrouter/free", label: "Auto (free models)"),
        SummaryModelPreset(id: "stepfun/step-3.5-flash:free", label: "Step 3.5 Flash (256k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-super-120b-a12b:free", label: "Nemotron 3 Super 120B (262k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-nano-30b-a3b:free", label: "Nemotron 3 Nano 30B (256k ctx)"),
        SummaryModelPreset(id: "arcee-ai/trinity-large-preview:free", label: "Trinity Large (131k ctx)"),
    ]

    static func menuPresets(
        _ presets: [SummaryModelPreset],
        currentModel: String,
        preserveCustomValue: Bool = true
    ) -> [SummaryModelPreset] {
        let trimmedModel = currentModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return presets }
        guard !presets.contains(where: { $0.id == trimmedModel }) else { return presets }
        guard preserveCustomValue else { return presets }
        return presets + [SummaryModelPreset(id: trimmedModel, label: "Custom: \(trimmedModel)")]
    }

    static func telemetryIdentifier(for model: String, backend: MeetingSummaryBackend) -> String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return "unknown" }

        let presets = backend.presets
        return presets.contains(where: { $0.id == trimmedModel }) ? trimmedModel : "custom"
    }
}

enum MeetingTemplatePreset: String, CaseIterable, Identifiable {
    case general
    case oneOnOne
    case standup
    case interview
    case lecture
    case customerCall
    case planning

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general:
            "General Meeting"
        case .oneOnOne:
            "1:1"
        case .standup:
            "Standup"
        case .interview:
            "Interview"
        case .lecture:
            "Lecture"
        case .customerCall:
            "Customer Call"
        case .planning:
            "Planning"
        }
    }

    var detail: String {
        switch self {
        case .general:
            "Balanced notes, decisions, and action items."
        case .oneOnOne:
            "Feedback, blockers, follow-ups, and commitments."
        case .standup:
            "Progress, next work, blockers, and owners."
        case .interview:
            "Signals, strengths, concerns, and follow-up questions."
        case .lecture:
            "Concepts, examples, questions, and study follow-ups."
        case .customerCall:
            "Pain points, requirements, objections, and next steps."
        case .planning:
            "Goals, scope, risks, milestones, and open questions."
        }
    }

    var instructions: String {
        switch self {
        case .general:
            """
            Follow this note template exactly:

            ## Meeting Summary
            A 2-3 sentence overview of what was discussed.

            ## Key Discussion Points
            - Bullet points of the main topics discussed

            ## Decisions Made
            - Bullet points of any decisions reached

            ## Action Items
            - [ ] Bullet points of tasks assigned or agreed upon, with owners if mentioned

            ## Notable Quotes
            - Any important or notable statements, if applicable
            """
        case .oneOnOne:
            """
            Follow this note template exactly:

            ## 1:1 Summary
            A concise overview of the conversation and current context.

            ## Wins and Progress
            - Bullet points of progress, positive signals, and completed work

            ## Blockers and Concerns
            - Bullet points of blockers, risks, or concerns discussed

            ## Feedback
            - Bullet points of feedback given or requested

            ## Action Items
            - [ ] Follow-up tasks, owners, and timing if mentioned
            """
        case .standup:
            """
            Follow this note template exactly:

            ## Standup Summary
            A concise overview of team status.

            ## Progress
            - What was completed or moved forward

            ## Next Up
            - What people plan to work on next

            ## Blockers
            - Blockers, dependencies, or risks

            ## Action Items
            - [ ] Follow-up tasks with owners if mentioned
            """
        case .interview:
            """
            Follow this note template exactly:

            ## Interview Summary
            A concise overview of the interview discussion.

            ## Key Signals
            - Evidence, examples, and signals observed

            ## Strengths
            - Strengths or positive indicators

            ## Concerns
            - Concerns, gaps, or unclear areas

            ## Follow-up Questions
            - Questions or topics to revisit
            """
        case .lecture:
            """
            Follow this note template exactly:

            ## Lecture Summary
            A concise overview of the session.

            ## Core Concepts
            - Main concepts and definitions

            ## Examples and Evidence
            - Examples, cases, formulas, or references mentioned

            ## Questions
            - Questions raised or unclear points

            ## Follow-ups
            - [ ] Study tasks, readings, or practice items
            """
        case .customerCall:
            """
            Follow this note template exactly:

            ## Customer Call Summary
            A concise overview of the customer conversation.

            ## Customer Goals
            - Desired outcomes, priorities, and success criteria

            ## Pain Points
            - Problems, blockers, or frustrations mentioned

            ## Requirements
            - Feature, workflow, technical, or commercial requirements

            ## Objections and Risks
            - Concerns, objections, or adoption risks

            ## Next Steps
            - [ ] Follow-up tasks, owners, and timing if mentioned
            """
        case .planning:
            """
            Follow this note template exactly:

            ## Planning Summary
            A concise overview of the plan discussed.

            ## Goals
            - Outcomes and priorities

            ## Scope
            - In-scope work, out-of-scope work, and dependencies

            ## Risks and Open Questions
            - Risks, unknowns, and decisions still needed

            ## Milestones
            - Dates, phases, or checkpoints if mentioned

            ## Action Items
            - [ ] Follow-up tasks with owners if mentioned
            """
        }
    }
}
