import Foundation

/// Which engine streams the live preview for a dictation.
///
/// The preview uses the selected model when it already streams, otherwise the dedicated Parakeet Realtime EOU
/// 120M model when downloaded, otherwise on-device Apple Speech when authorized and available. The preview never
/// decides the final text: the selected model's full-clip pass does.
enum LivePreviewEnginePolicy {
    enum Choice: Sendable, Equatable {
        /// The selected model streams itself (today's realtime path).
        case finalModel
        /// A separate EOU engine streams beside the selected model.
        case dedicated
        /// On-device Apple Speech streams beside the selected model when the dedicated EOU model isn't downloaded.
        case appleSpeech
        case off(OffReason)

        var streams: Bool {
            if case .off = self { return false }
            return true
        }
    }

    enum OffReason: Sendable, Equatable {
        /// Action Button and in-app dictations have no keyboard strip to fill.
        case notKeyboard
        /// Notepad bursts have their own path.
        case notepad
        /// Neither the dedicated preview model nor on-device Apple Speech is available.
        case previewModelMissing
    }

    static func choose(
        selectedModelStreams: Bool,
        isKeyboardDictation: Bool,
        startsAsNotepad: Bool,
        previewModelDownloaded: Bool,
        appleSpeechAvailable: Bool = false
    ) -> Choice {
        if selectedModelStreams { return .finalModel }
        guard isKeyboardDictation else { return .off(.notKeyboard) }
        guard !startsAsNotepad else { return .off(.notepad) }
        if previewModelDownloaded { return .dedicated }
        if appleSpeechAvailable { return .appleSpeech }
        return .off(.previewModelMissing)
    }
}

/// When the dedicated preview engine holds its model in memory. It loads lazily on the first dictation that uses it
/// and lets go under memory pressure, but never in the middle of a dictation it is streaming.
struct LivePreviewResidency: Sendable, Equatable {
    enum Action: Sendable, Equatable {
        case none
        case unload
    }

    private(set) var isLoaded = false
    private(set) var isStreaming = false
    private(set) var unloadsWhenIdle = false

    mutating func streamingStarted() {
        isLoaded = true
        isStreaming = true
    }

    mutating func streamingEnded() -> Action {
        isStreaming = false
        guard unloadsWhenIdle else { return .none }
        return unload()
    }

    mutating func memoryWarning() -> Action {
        guard isLoaded else { return .none }
        if isStreaming {
            unloadsWhenIdle = true
            return .none
        }
        return unload()
    }

    /// The selected model became the preview model (one engine now does both) or the preview model was removed.
    mutating func dedicatedEngineNotNeeded() -> Action {
        guard isLoaded else { return .none }
        if isStreaming {
            unloadsWhenIdle = true
            return .none
        }
        return unload()
    }

    private mutating func unload() -> Action {
        isLoaded = false
        unloadsWhenIdle = false
        return .unload
    }
}

/// The Settings row that offers the preview model when it is missing.
enum LivePreviewDownloadOffer: Sendable, Equatable {
    case hidden
    case available(sizeLabel: String)
    case downloading(progress: Double?)
    /// The download service runs one model at a time; starting this one would cancel the other.
    case waitingForOtherDownload

    /// What the app downloads for Parakeet Realtime EOU 120M (320 ms): the three .mlmodelc bundles and their JSON,
    /// summed from the Hugging Face tree of FluidInference/parakeet-realtime-eou-120m-coreml on 2026-10-16.
    static let previewModelBytes: Int64 = 224_240_384

    static func state(
        previewModelDownloaded: Bool,
        selectedModelStreams: Bool,
        previewDownloadProgress: Double?,
        isPreviewDownloading: Bool,
        otherDownloadActive: Bool
    ) -> LivePreviewDownloadOffer {
        guard !previewModelDownloaded, !selectedModelStreams else { return .hidden }
        if isPreviewDownloading { return .downloading(progress: previewDownloadProgress) }
        if otherDownloadActive { return .waitingForOtherDownload }
        return .available(sizeLabel: sizeLabel(bytes: previewModelBytes))
    }

    static func sizeLabel(bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_000_000
        if megabytes >= 1_000 {
            return String(format: "%.1f GB", megabytes / 1_000)
        }
        return "\(Int(megabytes.rounded())) MB"
    }
}
