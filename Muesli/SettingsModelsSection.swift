import SwiftUI

enum SettingsModelsTab: String, CaseIterable, Identifiable {
    case dictation = "Dictation"
    case cleanup = "Cleanup"
    var id: Self { self }
}

extension SettingsView {
    var modelSettings: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            Picker("Model type", selection: $modelsTab) {
                ForEach(SettingsModelsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("models.tab")

            switch modelsTab {
            case .dictation:
                dictationModelSettings
            case .cleanup:
                CleanupModelCard()
            }
        }
    }

    var dictationModelSettings: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    TranscriptionModelSelector(
                        selection: $coordinator.selectedTranscriptionModel,
                        downloadedModels: coordinator.downloadedTranscriptionModels,
                        showsHeader: false,
                        compact: true,
                        preparation: coordinator.modelPreparation,
                        onSelect: coordinator.selectTranscriptionModel
                    )
                    ModelReadinessView(
                        state: coordinator.modelPreparation,
                        modelName: coordinator.selectedTranscriptionModel.shortName,
                        retry: coordinator.prepareModel,
                        cancel: coordinator.cancelModelDownload
                    )
                    if coordinator.livePreviewDownloadOffer != .hidden {
                        Divider().overlay(MuesliTheme.surfaceBorder)
                        LivePreviewDownloadRow(
                            offer: coordinator.livePreviewDownloadOffer,
                            onDownload: coordinator.downloadLivePreviewModel,
                            onCancel: coordinator.cancelLivePreviewDownload
                        )
                    }
                    Divider().overlay(MuesliTheme.surfaceBorder)
                    SettingsRow(
                        icon: "iphone",
                        title: "Execution",
                        value: SettingsPresentation.executionLabel(remoteProcessingActive: SettingsPresentation.currentRemoteProcessingActive)
                    )
                }
                .padding(MuesliTheme.spacing16)
            }

            if !downloadedTranscriptionModels.isEmpty || modelRemovalErrorMessage != nil {
                downloadedModelsSettings
            }
        }
    }

    var downloadedModelsSettings: some View {
        MuesliSurface(cornerRadius: MuesliTheme.cornerLarge) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Label("Downloaded Models", systemImage: "internaldrive")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                }

                if let modelRemovalErrorMessage {
                    Label(modelRemovalErrorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if downloadedTranscriptionModels.isEmpty {
                    Text("No transcription models are stored locally.")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.vertical, MuesliTheme.spacing4)
                } else {
                    ForEach(Array(downloadedTranscriptionModels.enumerated()), id: \.element.id) { index, model in
                        if index > 0 {
                            Divider().overlay(MuesliTheme.surfaceBorder)
                        }
                        downloadedModelRow(model)
                    }
                }

                if !coordinator.canRemoveDownloadedModels,
                   modelBeingRemoved == nil,
                   !downloadedTranscriptionModels.isEmpty {
                    Text("Finish the current recording, transcription, or model download before removing a model.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(MuesliTheme.spacing16)
        }
    }

    func downloadedModelRow(_ model: LocalTranscriptionModel) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            TranscriptionModelLogo(model: model)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                HStack(spacing: MuesliTheme.spacing4) {
                    Text(model.displayName)
                        .font(.system(.subheadline, design: .rounded, weight: .semibold))
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                    if model == coordinator.selectedTranscriptionModel && coordinator.modelPreparation.isReady {
                        Text("Active")
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.accent)
                            .padding(.horizontal, MuesliTheme.spacing8)
                            .padding(.vertical, 2)
                            .background(MuesliTheme.accentSubtle)
                            .clipShape(Capsule())
                    }
                }
                Text(model.estimatedSizeLabel)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            Spacer(minLength: MuesliTheme.spacing8)

            if modelBeingRemoved == model {
                ProgressView()
                    .tint(MuesliTheme.destructive)
                    .frame(width: 36, height: 36)
                    .accessibilityLabel("Removing \(model.displayName)")
            } else {
                Button {
                    modelRemovalErrorMessage = nil
                    modelPendingRemoval = model
                    isModelRemovalConfirmationPresented = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MuesliTheme.destructive)
                        .frame(width: 36, height: 36)
                        .background(MuesliTheme.destructive.opacity(0.10))
                        .clipShape(Circle())
                        .frame(width: SettingsAccessibility.minimumTapTarget, height: SettingsAccessibility.minimumTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!coordinator.canRemoveDownloadedModels)
                .accessibilityLabel("Remove \(model.displayName)")
                .accessibilityIdentifier("model.remove.\(model.rawValue)")
            }
        }
    }

    var downloadedTranscriptionModels: [LocalTranscriptionModel] {
        LocalTranscriptionModel.allCases.filter { model in
            if model == .appleSpeech { return false }
            return coordinator.downloadedTranscriptionModels.contains(model)
        }
    }

    func modelRemovalConfirmationMessage(for model: LocalTranscriptionModel) -> String {
        let storage = "This permanently removes \(model.displayName) from this iPhone and frees its local storage."
        guard model == coordinator.selectedTranscriptionModel else { return storage }
        return "\(storage) It remains selected but unavailable until you select it again to download it."
    }

    func removeDownloadedModel(_ model: LocalTranscriptionModel) {
        modelBeingRemoved = model
        modelRemovalErrorMessage = nil
        Task {
            do {
                try await coordinator.removeDownloadedModel(model)
            } catch {
                modelRemovalErrorMessage = error.localizedDescription
            }
            modelBeingRemoved = nil
        }
    }
}

/// Offers the Parakeet Realtime model that streams the keyboard's live preview beside the selected model.
struct LivePreviewDownloadRow: View {
    let offer: LivePreviewDownloadOffer
    let onDownload: () -> Void
    var onCancel: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: "text.viewfinder")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(detail)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            Spacer()
            if case .downloading(let progress) = offer {
                HStack(spacing: MuesliTheme.spacing8) {
                    if let progress {
                        ProgressView(value: progress).frame(width: 56)
                    } else {
                        ProgressView()
                    }
                    if let onCancel {
                        Button("Stop", action: onCancel)
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.destructive)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(MuesliTheme.destructive.opacity(0.12))
                            .clipShape(Capsule())
                            .accessibilityIdentifier("settings.livePreviewCancelDownload")
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if case .available = offer { onDownload() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.livePreviewDownload")
    }

    var title: String {
        switch offer {
        case .available(let size): "Download live preview model (\(size))"
        case .downloading: "Downloading live preview model"
        case .waitingForOtherDownload, .hidden: "Live preview model"
        }
    }

    var detail: String {
        switch offer {
        case .waitingForOtherDownload: "Available after the current download finishes"
        default: "Shows words in the keyboard while you speak. Your selected model still writes the text."
        }
    }
}
