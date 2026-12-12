import AppKit
import MDMCore
import StowOrganizer
import SwiftUI

struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case access, sorter, categories, browser, media

        var title: String {
            switch self {
            case .access: "Folder & Dock Access"
            case .sorter: "Choose Your AI Sorter"
            case .categories: "Choose Your Folders"
            case .browser: "Connect Your Browser"
            case .media: "Download video and audio"
            }
        }
    }

    struct CategoryDraft: Identifiable {
        let id: String
        var name: String
        var selected = true
    }

    let authStore: BridgeAuthStore
    let close: (Bool) -> Void

    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.colorScheme) private var scheme
    @AppStorage(OrganizerModel.onboardingKey) private var completed = false
    @AppStorage(OrganizerModel.watchDesktopKey) private var watchDesktopPreference = false
    @AppStorage(OrganizerModel.cloudAutomaticKey) private var cloudAutomaticPreference = false
    @AppStorage("aiSortingEnabled") private var aiEnabledPreference = true
    @AppStorage("aiEngine") private var enginePreference = AIEngineChoice.apple.rawValue
    @AppStorage("aiOllamaModel") private var ollamaPreference = "llama3.2"
    @AppStorage("aiCloudEndpoint") private var endpointPreference = ""
    @AppStorage("aiCloudModel") private var cloudModelPreference = ""
    @AppStorage("aiCloudSnippet") private var cloudSnippetPreference = false
    @AppStorage(MediaResolver.enabledKey) private var mediaDownloadsPreference = false
    @AppStorage(MediaResolver.verifiedVersionKey) private var mediaVerifiedVersionPreference = ""

    @State private var step: Step = .access
    @State private var working = false
    @State private var error: String?
    @State private var watchDesktop = false
    @State private var configureDock = false
    @State private var aiEnabled = true
    @State private var aiEngine = AIEngineChoice.apple
    @State private var advanced = false
    @State private var ollamaModel = ""
    @State private var endpoint = ""
    @State private var cloudModel = ""
    @State private var apiKey = ""
    @State private var cloudAutomatic = false
    @State private var review: CategoryReview?
    @State private var categories: [CategoryDraft] = []
    @State private var tidy = false
    @State private var wantsMediaDownloads = false
    @State private var mediaStatus: MediaSetupStatus = .notSetUp

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(step.rawValue + 1) of \(Step.allCases.count)").font(Theme.captionFont).foregroundStyle(.secondary)
                Text(step.title).font(Theme.sheetHeading).accessibilityAddTraits(.isHeader)
            }
            switch step {
            case .access: accessStep
            case .sorter: sorterStep
            case .categories: categoriesStep
            case .browser: browserStep
            case .media: mediaStep
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout)
            }
            HStack {
                if step != .media {
                    Button("Set Up Later") { close(false) }.disabled(working)
                }
                if step != .access {
                    Button("Back", action: goBack).disabled(working)
                }
                Spacer()
                if working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                nextAction
            }
        }
        .padding(32)
        .frame(width: 520, alignment: .leading)
        .background(Theme.bgPage(scheme))
        .interactiveDismissDisabled(working)
        .onAppear {
            watchDesktop = watchDesktopPreference
            aiEnabled = aiEnabledPreference
            aiEngine = AIEngineChoice(rawValue: enginePreference) ?? .apple
            if organizer.isIsolated && aiEngine == .byok { aiEngine = .apple }
            advanced = aiEngine == .ollama || aiEngine == .byok
            ollamaModel = ollamaPreference
            endpoint = endpointPreference
            cloudModel = cloudModelPreference
            cloudAutomatic = cloudAutomaticPreference
            wantsMediaDownloads = mediaDownloadsPreference && !mediaVerifiedVersionPreference.isEmpty
            mediaStatus = .notSetUp
        }
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Allow Holen to watch \(manager.downloadDirectory.lastPathComponent) and sort new arrivals.")
            Text(manager.downloadDirectory.path).font(Theme.captionFont).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Existing files stay where they are until you review a Tidy preview.")
                .foregroundStyle(.secondary)
            #if !STOW_BETA
            Toggle("Also watch Desktop", isOn: $watchDesktop)
            #endif
            if organizer.canOfferDockSetup {
                Toggle("Show Recent Downloads in the Dock (experimental)", isOn: $configureDock)
            }
            Text("Recent Downloads is also available from Holen in the menu bar.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var sorterStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Use AI for sorting", isOn: $aiEnabled)
            if aiEnabled {
                Picker("Sorter", selection: $aiEngine) {
                    Text("Apple on-device").tag(AIEngineChoice.apple)
                    Text("Direct local model").tag(AIEngineChoice.direct)
                    if advanced || aiEngine == .ollama || aiEngine == .byok {
                        Text("Ollama on this Mac").tag(AIEngineChoice.ollama)
                        if !organizer.isIsolated { Text("Your cloud provider").tag(AIEngineChoice.byok) }
                    }
                }
                if aiEngine == .apple {
                    Text(AppleClassificationEngine.isAvailable
                         ? "Apple’s on-device model is available on this Mac."
                         : "Apple’s on-device model is unavailable. Holen will use offline rules.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if aiEngine == .direct { DirectModelsView() }
                DisclosureGroup("Advanced options", isExpanded: $advanced) {
                    if aiEngine == .ollama {
                        TextField("Ollama model", text: $ollamaModel)
                    } else if aiEngine == .byok {
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("HTTPS chat-completions endpoint", text: $endpoint)
                            TextField("Model name", text: $cloudModel)
                            SecureField("API key (leave empty to use saved key)", text: $apiKey)
                            Toggle("Allow automatic cloud sorting of new arrivals", isOn: $cloudAutomatic)
                            Text("Cloud sorting sends file names and source details to the provider you choose. Category discovery uses local data only.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Choose Ollama or a cloud provider from the Sorter menu.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: aiEngine) { _, value in
                    if value == .ollama || value == .byok { advanced = true }
                }
            } else {
                Text("Holen will use offline rules.").foregroundStyle(.secondary)
            }
        }
    }

    private var categoriesStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let review {
                if categories.isEmpty {
                    Text("Holen will sort by file type until you add a folder.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(review.usedModel
                         ? "Your local model suggested these folders from file and folder names."
                         : "These suggestions come from offline rules and the types of files already here.")
                    Text("Choose up to five folders. Selected existing folders can receive new downloads.")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach($categories) { $category in
                        HStack {
                            Toggle("Use \(category.name)", isOn: $category.selected).labelsHidden()
                                .accessibilityLabel("Use \(category.name)")
                            TextField("Folder name", text: $category.name).disabled(!category.selected)
                            if review.isExistingFolder(category.name) {
                                Text("Existing").font(Theme.captionFont).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Tidy Existing Files…") { confirmCategories(tidyExisting: true) }.disabled(working)
                    Button("Scan Again", action: scanCategories).disabled(working)
                }
            } else if working {
                Text("Reading file and folder names…").foregroundStyle(.secondary)
            } else {
                Button("Scan Folders", action: scanCategories)
            }
        }
    }

    private var browserStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if organizer.isIsolated {
                Text("Browser pairing is disabled in this isolated session.")
            } else {
                BrowserSetupView(authStore: authStore)
            }
            Text("Holen can sort files saved to your watched folder without an extension.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var mediaStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if organizer.isIsolated {
                Text("Video and audio downloads are disabled in this isolated session.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Holen can download video and audio from supported pages. This uses a separate helper that Holen downloads when you enable the feature.")
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Enable video and audio downloads", isOn: $wantsMediaDownloads)
                    .disabled(working)
                Text("You can change this later in Settings → Media.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                mediaStatusView
            }
        }
        .onChange(of: wantsMediaDownloads) { _, enabled in
            if !enabled {
                mediaStatus = .notSetUp
            }
        }
    }

    @ViewBuilder
    private var mediaStatusView: some View {
        switch mediaStatus {
        case .notSetUp:
            EmptyView()
        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Preparing…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .ready(let version):
            Label(
                version.isEmpty ? "Media helper is ready." : "Media helper is ready (yt-dlp \(version)).",
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout)
            .foregroundStyle(.green)
        case .blockedBySystemSecurity:
            Label(mediaStatus.userMessage ?? "", systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var nextAction: some View {
        switch step {
        case .access:
            Button("Allow Folder Access", action: grantAccess).keyboardShortcut(.defaultAction).disabled(working)
        case .sorter:
            Button("Continue", action: scanCategories).keyboardShortcut(.defaultAction).disabled(working)
        case .categories:
            Button("Start with New Downloads") { confirmCategories(tidyExisting: false) }
                .keyboardShortcut(.defaultAction).disabled(working || review == nil)
        case .browser:
            Button("Continue") { step = .media }.keyboardShortcut(.defaultAction).disabled(working)
        case .media:
            if organizer.isIsolated || !wantsMediaDownloads {
                Button("Finish Setup") { finish(enableMedia: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            } else if mediaStatus.isReady {
                Button("Finish Setup") { finish(enableMedia: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            } else if case .failed = mediaStatus {
                HStack(spacing: 8) {
                    Button("Continue Without It") { finish(enableMedia: false) }
                        .disabled(working)
                    Button("Try Again") { Task { await prepareMediaAndFinishIfReady() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working)
                }
            } else if case .blockedBySystemSecurity = mediaStatus {
                Button("Continue Without It") { finish(enableMedia: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            } else {
                Button("Continue") { Task { await prepareMediaAndFinishIfReady() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            }
        }
    }

    private func prepareMediaAndFinishIfReady() async {
        error = nil
        working = true
        mediaStatus = .preparing
        let status = await manager.media.prepare()
        mediaStatus = status
        working = false
        switch status {
        case .ready(let version):
            mediaVerifiedVersionPreference = version
            finish(enableMedia: true)
        case .blockedBySystemSecurity, .failed, .notSetUp, .preparing:
            mediaDownloadsPreference = false
            mediaVerifiedVersionPreference = ""
        }
    }

    private func goBack() {
        error = nil
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }

    private func grantAccess() {
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                try await organizer.planner.enableNewArrivals(in: manager.downloadDirectory)
                if watchDesktop {
                    try await organizer.planner.enableNewArrivals(in: organizer.desktopDirectory)
                }
                step = .sorter
            } catch {
                self.error = "Holen couldn’t read or save access to the folder. Check Files & Folders access in System Settings and try again."
            }
        }
    }

    private func scanCategories() {
        error = nil
        working = true
        step = .categories
        review = nil
        Task {
            defer { working = false }
            let model: Layer2Classifier?
            switch aiEnabled ? aiEngine : nil {
            case .apple where AppleClassificationEngine.isAvailable:
                model = Layer2Classifier(engine: AppleClassificationEngine())
            case .direct:
                model = organizer.directClassifier()
            case .ollama:
                model = Layer2Classifier(engine: OllamaClassificationEngine(model: ollamaModel))
            default:
                model = nil
            }
            do {
                let found = try await organizer.planner.discoverCategories(in: manager.downloadDirectory, using: model)
                categories = found.suggestions.map { CategoryDraft(id: $0, name: $0) }
                review = found
            } catch {
                self.error = "Holen couldn’t read this folder. Go back to check access, or scan again."
            }
        }
    }

    private func confirmCategories(tidyExisting: Bool) {
        guard let review else { return }
        let choices = Dictionary(uniqueKeysWithValues: categories.filter(\.selected).map {
            ($0.id, $0.name.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        guard CategorySuggestions.validated(Array(choices.values)).count == choices.count else {
            error = "Use a different, valid folder name for every selected row."
            return
        }
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                try await organizer.planner.confirmCategories(choices, from: review)
                tidy = tidyExisting
                step = .browser
            } catch {
                self.error = "Holen couldn’t save those folders. Check the names or scan again if a folder changed."
            }
        }
    }

    private func finish(enableMedia: Bool) {
        error = nil
        working = true
        Task {
            defer { working = false }
            if aiEnabled && aiEngine == .byok && !apiKey.isEmpty {
                do { try AIKeychain.save(apiKey) }
                catch { self.error = "Holen couldn’t save the API key. Go back to check it, or choose another sorter."; return }
            }
            let allowCloud = aiEnabled && aiEngine == .byok && cloudAutomatic
            aiEnabledPreference = aiEnabled
            enginePreference = aiEngine.rawValue
            ollamaPreference = ollamaModel
            endpointPreference = endpoint
            cloudModelPreference = cloudModel
            cloudAutomaticPreference = allowCloud
            mediaDownloadsPreference = enableMedia
            if !enableMedia {
                mediaVerifiedVersionPreference = ""
            }
            await organizer.configureAI(enabled: aiEnabled, engine: aiEngine.rawValue, ollamaModel: ollamaModel,
                                        cloudEndpoint: endpoint, cloudModel: cloudModel, cloudSnippet: cloudSnippetPreference,
                                        cloudAutomatic: allowCloud)
            watchDesktopPreference = watchDesktop
            organizer.watchDesktop = watchDesktop
            organizer.onboardingComplete = true
            completed = true
            if organizer.historyRecovered { organizer.startAutomaticSorting(manager: manager) }
            if configureDock && organizer.canOfferDockSetup {
                do { _ = try await organizer.setDockEnabled(true) }
                catch { organizer.message = "Holen couldn’t update the Dock. Recent Downloads is available in the menu bar." }
            }
            close(tidy)
        }
    }
}
