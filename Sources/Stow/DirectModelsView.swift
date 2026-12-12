import SwiftUI
import StowOrganizer

struct DirectModelsView: View {
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.colorScheme) private var scheme
    @AppStorage("directModelTier") private var selected = "balanced"
    @AppStorage(StowAccentOption.defaultsKey) private var accentOption = StowAccentOption.amber.rawValue
    @State private var downloading: String?
    @State private var verifying: String?
    @State private var fraction = 0.0
    @State private var verified: Set<String> = []
    @State private var error: String?
    @State private var downloader: DirectModelDownloader?
    @State private var pendingReplacement: DirectModel?

    private var accent: Color {
        Theme.accent(StowAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(DirectModelCatalog.all) { model in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Button {
                            selected = model.id
                            configure()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: selected == model.id ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(selected == model.id ? accent : Theme.textSecondary(scheme))
                                Text(model.title)
                                    .foregroundStyle(Theme.textPrimary(scheme))
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(downloading != nil)

                        Spacer(minLength: 8)

                        if downloading == model.id {
                            if verifying == model.id {
                                Text("Verifying…")
                                    .font(Theme.captionFont)
                                    .foregroundStyle(Theme.textSecondary(scheme))
                            } else {
                                Button("Cancel") { downloader?.cancel() }
                            }
                        } else if verified.contains(model.id) {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(accent)
                                Text("Ready")
                                    .font(Theme.captionFont)
                                    .foregroundStyle(Theme.textSecondary(scheme))
                            }
                            Button("Delete") { remove(model) }
                                .disabled(downloading != nil)
                        } else {
                            Button("Download") { requestDownload(model) }
                                .disabled(downloading != nil || organizer.isIsolated)
                        }
                    }

                    if downloading == model.id {
                        let shownFraction = verifying == model.id ? 1.0 : fraction
                        HStack(spacing: 8) {
                            Text(shownFraction.formatted(.percent.precision(.fractionLength(0))))
                                .font(Theme.tabularFont)
                                .foregroundStyle(Theme.textSecondary(scheme))
                                .frame(width: 34, alignment: .leading)
                            IDMProgressBar(value: shownFraction, compact: true)
                                .frame(height: 4)
                        }
                    }

                    if model.id == "accurate" {
                        Text("Llama 3.2 Community License applies.")
                            .font(Theme.captionFont)
                            .foregroundStyle(Theme.textSecondary(scheme))
                    }
                }
            }

            if let error {
                Text(error)
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.errorText(scheme))
            } else if !verified.isEmpty && !organizer.isLlamaCliInstalled {
                Text("The local model runner isn’t installed in this build, so sorting stays on offline rules.")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.errorText(scheme))
            } else if verified.isEmpty && downloading == nil {
                Text("AI sorting stays on offline rules until a model is verified.")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.textSecondary(scheme))
            }
        }
        .task { await refresh() }
        .alert("Replace the downloaded model?", isPresented: Binding(
            get: { pendingReplacement != nil },
            set: { if !$0 { pendingReplacement = nil } }
        ), presenting: pendingReplacement) { target in
            Button("Cancel", role: .cancel) { pendingReplacement = nil }
            Button("Replace", role: .destructive) {
                pendingReplacement = nil
                replaceAndDownload(target)
            }
        } message: { target in
            Text("Only one direct model is kept ready at a time. Replacing deletes the existing model (~0.5–2 GB freed) before downloading \(target.title).")
        }
    }

    private func refresh() async {
        let worker = DirectModelDownloader(directory: organizer.modelsDirectory)
        let found = await Task.detached { Set(DirectModelCatalog.all.filter { worker.isVerified($0) }.map(\.id)) }.value
        verified = found
    }

    private func requestDownload(_ model: DirectModel) {
        if verified.contains(where: { $0 != model.id }) {
            pendingReplacement = model
            return
        }
        download(model)
    }

    private func replaceAndDownload(_ target: DirectModel) {
        let worker = DirectModelDownloader(directory: organizer.modelsDirectory)
        for existing in DirectModelCatalog.all where existing.id != target.id && verified.contains(existing.id) {
            do {
                try worker.remove(existing)
                verified.remove(existing.id)
            } catch {
                self.error = "Couldn’t remove the previous model before replacing it."
                return
            }
        }
        download(target)
    }

    private func download(_ model: DirectModel) {
        let worker = DirectModelDownloader(directory: organizer.modelsDirectory)
        downloader = worker
        downloading = model.id
        verifying = nil
        fraction = 0
        error = nil
        Task {
            do {
                _ = try await worker.download(
                    model,
                    progress: { value in Task { @MainActor in fraction = value } },
                    verifying: { Task { @MainActor in verifying = model.id; fraction = 1.0 } }
                )
                selected = model.id
                verified.insert(model.id)
                configure()
            } catch is CancellationError {
                // Explicit cancellation resets quietly without leaving a failure message.
            } catch let urlError as URLError where urlError.code == .cancelled {
                // URLSession reports cancellation via URLError(.cancelled).
            } catch let modelError as DirectModelError {
                switch modelError {
                case .checksumMismatch:
                    self.error = "That file didn’t match its checksum, so Holen deleted it. Try the download again."
                case .insufficientSpace:
                    self.error = "Not enough free space for this model (needs \(model.formattedSize))."
                case .invalidModel, .badResponse:
                    self.error = "Download didn’t finish. Check your connection and try again."
                }
            } catch {
                self.error = "Download didn’t finish. Check your connection and try again."
            }
            verifying = nil
            downloading = nil
            downloader = nil
        }
    }

    private func remove(_ model: DirectModel) {
        do {
            try DirectModelDownloader(directory: organizer.modelsDirectory).remove(model)
            verified.remove(model.id)
            error = nil
            configure()
        } catch {
            self.error = "Couldn’t remove the model."
        }
    }

    private func configure() {
        Task {
            let d = UserDefaults.standard
            await organizer.configureAI(
                enabled: d.object(forKey: "aiSortingEnabled") as? Bool ?? true,
                engine: d.string(forKey: "aiEngine") ?? "apple",
                ollamaModel: d.string(forKey: "aiOllamaModel") ?? "llama3.2",
                cloudEndpoint: d.string(forKey: "aiCloudEndpoint") ?? "",
                cloudModel: d.string(forKey: "aiCloudModel") ?? "",
                cloudSnippet: d.bool(forKey: "aiCloudSnippet"),
                cloudAutomatic: d.bool(forKey: OrganizerModel.cloudAutomaticKey)
            )
        }
    }
}
