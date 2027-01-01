import MagpieCore
import SwiftUI

struct SettingsView: View {
    @Environment(ModelRegistryStore.self) private var models
    @Environment(PlaybackController.self) private var playback

    @State private var tokenDraft = ""
    @State private var tokenFeedback: String?
    @State private var isAddModelPresented = false
    @State private var actionError: String?
    @State private var dismissedModelsError: String?

    private var visibleModelsError: String? {
        guard let error = models.lastError, error != dismissedModelsError else { return nil }
        return error
    }

    var body: some View {
        Form {
            if let error = visibleModelsError {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss") {
                            dismissedModelsError = error
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            }

            Section {
                ForEach(models.catalog) { descriptor in
                    ModelRowView(
                        descriptor: descriptor,
                        installState: models.state(for: descriptor.id),
                        neuralEngineState: models.neuralEngineStates[descriptor.id],
                        isActive: models.activeModelID == descriptor.id,
                        onDownload: { models.download(modelID: descriptor.id) },
                        onCancel: { models.cancelDownload(modelID: descriptor.id) },
                        onActivate: {
                            Task { await models.activate(modelID: descriptor.id) }
                        },
                        onDelete: {
                            Task {
                                do {
                                    try await models.delete(modelID: descriptor.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        }
                    )
                }

                Button {
                    isAddModelPresented = true
                } label: {
                    Label("Add Community Model", systemImage: "plus.circle")
                }
            } header: {
                Text("TTS Models")
            } footer: {
                if NeuTTSSynthesizer.isRuntimeLinked {
                    if let version = NeuTTSSynthesizer.runtimeVersion {
                        Text("NeuTTS runtime v\(version) linked and ready for on-device synthesis.")
                    } else {
                        Text("NeuTTS runtime linked and ready for on-device synthesis.")
                    }
                } else {
                    Text("Local weights run on-device. For NeuTTS models, run scripts/setup_neutts.sh once to link the native runtime XCFramework.")
                }
            }

            Section {
                SecureField("Hugging Face Read Token (hf_...)", text: $tokenDraft)
                HStack {
                    Button("Save Token") {
                        saveToken()
                    }
                    .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if models.hasHuggingFaceToken {
                        Button("Clear Token", role: .destructive) {
                            clearToken()
                        }
                    }

                    Spacer()

                    if models.hasHuggingFaceToken {
                        Label("Stored in Keychain", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let tokenFeedback {
                    Text(tokenFeedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Hugging Face Access")
            } footer: {
                Text("Gated models such as neuphonic/neutts-mini-1 require accepting terms on Hugging Face before downloading with your token.")
            }

            Section("Playback Defaults") {
                HStack {
                    Text("Speed")
                    Slider(
                        value: Binding(
                            get: { Double(playback.playbackRate) },
                            set: { newValue in
                                Task { await playback.setRate(Float(newValue)) }
                            }
                        ),
                        in: 0.75...2.0,
                        step: 0.05
                    )
                    Text(ReaderNumberFormatting.formatMultiplier(Double(playback.playbackRate), suffix: "x"))
                        .font(.body.monospacedDigit())
                        .frame(width: 48, alignment: .trailing)
                }
            }
        }
        .onChange(of: models.lastError) { _, newValue in
            if newValue == nil {
                dismissedModelsError = nil
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .sheet(isPresented: $isAddModelPresented) {
            AddCustomModelSheet()
        }
        .alert(
            "Operation Failed",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                actionError = nil
            }
        } message: {
            Text(actionError ?? "")
        }
    }

    private func saveToken() {
        do {
            try models.saveHuggingFaceToken(tokenDraft)
            tokenDraft = ""
            tokenFeedback = String(localized: "Token saved to Keychain.")
        } catch {
            tokenFeedback = error.localizedDescription
        }
    }

    private func clearToken() {
        do {
            try models.saveHuggingFaceToken(nil)
            tokenFeedback = String(localized: "Token removed.")
        } catch {
            tokenFeedback = error.localizedDescription
        }
    }
}

private struct ModelRowView: View {
    let descriptor: TTSModelDescriptor
    let installState: ModelInstallState
    let neuralEngineState: NeuralEngineInstallState?
    let isActive: Bool
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onActivate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(descriptor.localizedName)
                            .font(.headline)
                        if isActive {
                            Text("Active")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        if descriptor.isGated {
                            Text("Gated")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.15), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(descriptor.localizedSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        Text(descriptor.runtime.localizedDisplayName)
                        if descriptor.estimatedSizeMB > 0 {
                            Text("~\(descriptor.estimatedSizeMB) MB")
                        }
                        Text(descriptor.localizedLicenseSummary)
                        if let homepageURL = descriptor.homepageURL {
                            Link("Model Page", destination: homepageURL)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 8)

                actionControls
            }

            if case .downloading(let progress, let currentFile) = installState {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                    Text("Downloading \(currentFile) (\(Int((progress * 100).rounded()))%)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if case .verifying = installState {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Verifying SHA256 checksums…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if case .failed(let message) = installState {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if case .installed = installState, let neuralEngineState {
                switch neuralEngineState {
                case .downloading(let progress):
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: progress)
                        Text("Downloading Neural Engine acceleration (\(Int((progress * 100).rounded()))%)…")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                case .ready:
                    Text("Neural Engine acceleration ready")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Text("Neural Engine download failed: \(message)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .unavailable, .idle:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionControls: some View {
        switch installState {
        case .builtIn:
            if !isActive {
                Button("Use", action: onActivate)
            }
        case .notInstalled:
            Button("Download", action: onDownload)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        case .downloading, .verifying:
            Button("Cancel", role: .cancel, action: onCancel)
                .controlSize(.small)
        case .installed:
            HStack(spacing: 8) {
                if !isActive {
                    Button("Use", action: onActivate)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
            }
        case .failed:
            Button("Retry", action: onDownload)
                .controlSize(.small)
        }
    }
}

private struct AddCustomModelSheet: View {
    @Environment(ModelRegistryStore.self) private var models
    @Environment(\.dismiss) private var dismiss

    enum SourceKind: CaseIterable, Identifiable {
        case huggingFace
        case mirror

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .huggingFace: "Hugging Face Repo"
            case .mirror: "Mirror URL"
            }
        }
    }

    @State private var sourceKind: SourceKind = .huggingFace
    @State private var name = ""
    @State private var input = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Source", selection: $sourceKind) {
                    ForEach(SourceKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                TextField("Display Name (optional)", text: $name)

                if sourceKind == .huggingFace {
                    TextField("Repository ID (e.g. neuphonic/neutts-mini-1)", text: $input)
                } else {
                    TextField("Base URL (e.g. https://example.com/neutts-mini-1/)", text: $input)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Community Model")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { submit() }
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 240)
    }

    private func submit() {
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                if sourceKind == .huggingFace {
                    try await models.addCustomHuggingFaceRepo(repoID: input, displayName: name)
                } else {
                    try models.addCustomMirrorModel(name: name, baseURLString: input)
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}
