import AppKit
import MDMCore
import StowOrganizer
import SwiftUI

struct SettingsView: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    let authStore: BridgeAuthStore
    @AppStorage(Popups.askBeforeDownloadKey) private var askBeforeDownload = true
    @AppStorage(Popups.showProgressKey) private var showProgress = false
    @AppStorage(Popups.showCompleteKey) private var showComplete = true
    @AppStorage(SecureDNSProxy.enabledKey) private var useSecureDNS = false
    @AppStorage(MediaResolver.enabledKey) private var mediaDownloadsEnabled = false
    @AppStorage(MediaResolver.verifiedVersionKey) private var mediaVerifiedVersion = ""
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceMode = AppearanceMode.system.rawValue
    @AppStorage(StowAccentOption.defaultsKey) private var accentOption = StowAccentOption.amber.rawValue
    @AppStorage(OrganizerModel.watchDesktopKey) private var watchDesktop = false
    @AppStorage("aiSortingEnabled") private var aiEnabled = true
    @AppStorage(OrganizerModel.cloudAutomaticKey) private var cloudAutomatic = false
    @AppStorage("aiEngine") private var aiEngine = AIEngineChoice.apple.rawValue
    @AppStorage("aiOllamaModel") private var ollamaModel = "llama3.2"
    @AppStorage("aiCloudEndpoint") private var cloudEndpoint = ""
    @AppStorage("aiCloudModel") private var cloudModel = ""
    @AppStorage("aiCloudSnippet") private var cloudSnippet = false
    @State private var apiKey = ""
    @State private var keyMessage = ""
    @State private var aiStatusMessage = ""
    @State private var detectedOllamaModels: [String] = []
    @State private var checkingAI = false
    @State private var advancedAI = false
    @State private var dockEnabled = false
    @State private var dockBusy = false
    @State private var dockMessage = ""
    @State private var mediaStatus: MediaSetupStatus = .notSetUp
    @State private var mediaBusy = false

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            appearance.tabItem { Label("Appearance", systemImage: "paintpalette") }
            sorting.tabItem { Label("Sorting", systemImage: "folder") }
            browsers.disabled(organizer.isIsolated).tabItem { Label("Browsers & CLI", systemImage: "globe") }
            media.disabled(organizer.isIsolated).tabItem { Label("Media", systemImage: "play.rectangle") }
        }
        .frame(width: 620, height: 520)
        .onChange(of: aiEnabled) { _, _ in updateAI(); aiStatusMessage = "" }
        .onChange(of: aiEngine) { _, _ in updateAI(); aiStatusMessage = ""; refreshOllamaModelsIfNeeded() }
        .onChange(of: ollamaModel) { _, _ in updateAI() }
        .onChange(of: cloudEndpoint) { _, _ in updateAI() }
        .onChange(of: cloudModel) { _, _ in updateAI() }
        .onChange(of: cloudSnippet) { _, _ in updateAI() }
        .onChange(of: cloudAutomatic) { _, _ in updateAI() }
        .onChange(of: watchDesktop) { _, enabled in
            Task {
                if enabled {
                    do { try await organizer.planner.enableNewArrivals(in: organizer.desktopDirectory) }
                    catch {
                        watchDesktop = false
                        organizer.message = "Holen couldn’t read Desktop. Check Files & Folders access in System Settings."
                        return
                    }
                }
                organizer.watchDesktop = watchDesktop
                if organizer.isWatching { organizer.startAutomaticSorting(manager: manager) }
            }
        }
        .onChange(of: useSecureDNS) { _, enabled in if enabled { try? SecureDNSProxy.shared.ensureStarted() } }
    }

    private var general: some View {
        @Bindable var manager = manager
        return Form {
            Section("Downloads") {
                LabeledContent("Save to") {
                    HStack {
                        Text(manager.downloadDirectory.path).lineLimit(1).truncationMode(.middle)
                        #if STOW_BETA
                        Button("Show Inbox") { NSWorkspace.shared.open(manager.downloadDirectory) }
                        #else
                        Button("Choose…", action: chooseFolder).disabled(organizer.isIsolated)
                        #endif
                    }
                }
                #if !STOW_BETA
                Toggle("Also watch ~/Desktop", isOn: $watchDesktop)
                #endif
                Button("Run Setup…") {
                    openWindow(id: "main")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .showOnboarding, object: nil) }
                }
                Text("Existing subfolders are untouched. Browser downloads wait 5 s after finishing; script writes wait 120 s.").font(.caption).foregroundStyle(.secondary)
                Button("Tidy Downloads…") {
                    openWindow(id: "main")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: .showTidy, object: nil) }
                }
                #if STOW_BETA
                Text("Drag sorted files from Recent Downloads in the menu bar. Your Dock stays unchanged.").font(.callout)
                #else
                Toggle("Show recent downloads in Dock (experimental)", isOn: Binding(get: { dockEnabled }, set: { enabled in
                    dockBusy = true
                    Task {
                        do { dockEnabled = try await organizer.setDockEnabled(enabled); dockMessage = "" }
                        catch { dockMessage = "Could not update the Dock: \(error.localizedDescription)"; dockEnabled = await organizer.dockEnabled() }
                        dockBusy = false
                    }
                })).disabled(dockBusy || organizer.isIsolated)
                if !dockMessage.isEmpty { Text(dockMessage).foregroundStyle(.secondary) }
                Text("Turning this off restores the original Downloads stack when it has not been changed separately.").font(.caption).foregroundStyle(.secondary)
                #endif
                Stepper("Connections per download: \(manager.connectionsPerDownload)", value: $manager.connectionsPerDownload, in: 1...16)
                Stepper("Simultaneous downloads: \(manager.maxActiveDownloads)", value: $manager.maxActiveDownloads, in: 1...8)
            }
            Section("Pop-ups") {
                Toggle("Ask before downloading", isOn: $askBeforeDownload)
                Toggle("Show progress when a download starts", isOn: $showProgress)
                Toggle("Show a completion dialog", isOn: $showComplete)
            }
        }.formStyle(.grouped).task {
            #if !STOW_BETA
            dockEnabled = await organizer.dockEnabled()
            #endif
        }
    }

    private var appearance: some View {
        Form {
            Picker("Theme", selection: $appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in Text(mode.label).tag(mode.rawValue) }
            }
            Picker("Accent", selection: $accentOption) {
                ForEach(StowAccentOption.allCases) { option in
                    HStack(spacing: 8) {
                        Circle().fill(Theme.accent(option, scheme: scheme)).frame(width: 10, height: 10)
                        Text(option.label)
                    }
                    .tag(option.rawValue)
                }
            }
            Section("Preview") {
                let selected = StowAccentOption(rawValue: accentOption) ?? .amber
                HStack(spacing: 12) {
                    Text("Primary Action")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.textOnAccent(selected, scheme: scheme))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.accent(selected, scheme: scheme), in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                    Text("\(selected.label) · WCAG AA")
                        .font(Theme.captionFont).foregroundStyle(.secondary)
                }
            }
        }.formStyle(.grouped)
    }

    private var sorting: some View {
        Form {
            Section("Smart sorting") {
                Toggle("Use AI for sorting", isOn: $aiEnabled)
                Text("An available on-device model can help sort new downloads. Existing files stay in place until you review a Tidy preview.")
                    .font(.callout).foregroundStyle(.secondary)
                if aiEnabled {
                    Picker("Engine", selection: $aiEngine) {
                        Text("Apple on-device").tag(AIEngineChoice.apple.rawValue)
                        Text("Direct local model").tag(AIEngineChoice.direct.rawValue)
                        if advancedAI || aiEngine == AIEngineChoice.ollama.rawValue || aiEngine == AIEngineChoice.byok.rawValue {
                            Text("Ollama on this Mac").tag(AIEngineChoice.ollama.rawValue)
                            if !organizer.isIsolated { Text("Your cloud provider").tag(AIEngineChoice.byok.rawValue) }
                        }
                    }
                    DisclosureGroup("Advanced options", isExpanded: $advancedAI) {
                        Text("Choose Ollama or a cloud provider from the Engine menu.").font(.caption).foregroundStyle(.secondary)
                    }
                    if aiEngine == AIEngineChoice.direct.rawValue { DirectModelsView() }
                    if aiEngine == AIEngineChoice.ollama.rawValue {
                        TextField("Ollama model", text: $ollamaModel)
                        if !detectedOllamaModels.isEmpty {
                            Picker("Installed models", selection: $ollamaModel) {
                                ForEach(detectedOllamaModels, id: \.self) { model in
                                    Text(model).tag(model)
                                }
                            }
                        }
                    }
                    if aiEngine == AIEngineChoice.byok.rawValue {
                        Text("File names and source details will be sent to your selected provider.").foregroundStyle(.secondary)
                        TextField("HTTPS chat-completions endpoint", text: $cloudEndpoint)
                        TextField("Model name", text: $cloudModel)
                        HStack {
                            SecureField("API key", text: $apiKey)
                            Button("Save Key") {
                                do { try AIKeychain.save(apiKey); apiKey = ""; keyMessage = "Saved in Keychain." }
                                catch { keyMessage = "Could not save the key." }
                            }
                        }
                        if !keyMessage.isEmpty { Text(keyMessage).font(.caption) }
                        Toggle("Also send a short text preview", isOn: $cloudSnippet)
                        Toggle("Allow automatic cloud sorting of new arrivals", isOn: $cloudAutomatic)
                    } else {
                        Text("Uses the file name, source details and a short text preview. Processing stays on this Mac.").font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(checkingAI ? "Checking…" : "Check Availability") {
                            checkingAI = true
                            Task {
                                if aiEngine == AIEngineChoice.ollama.rawValue {
                                    detectedOllamaModels = await organizer.installedOllamaModels()
                                }
                                aiStatusMessage = await organizer.checkAIAvailability(
                                    engine: aiEngine,
                                    ollamaModel: ollamaModel,
                                    cloudEndpoint: cloudEndpoint,
                                    cloudModel: cloudModel
                                )
                                checkingAI = false
                            }
                        }.disabled(checkingAI)
                        if !aiStatusMessage.isEmpty {
                            Text(aiStatusMessage).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }.formStyle(.grouped).onAppear { refreshOllamaModelsIfNeeded() }
    }

    private var browsers: some View {
        Form {
            Section("Browser extension") {
                if !organizer.isIsolated { BrowserSetupView(authStore: authStore) }
            }
            Section("Command line") {
                Text("Use the bundled stow helper to start downloads or annotate and hold files.").font(.callout)
                Button("Show CLI Helper") {
                    let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/stow")
                    NSWorkspace.shared.activateFileViewerSelecting([helper])
                }
            }
            Section("Network") {
                Toggle("Use secure DNS (Cloudflare 1.1.1.1)", isOn: $useSecureDNS)
                Text("Off by default. When enabled, DNS lookups use Cloudflare.").font(.callout).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var media: some View {
        Form {
            Toggle("Enable video/audio downloads (yt-dlp)", isOn: Binding(
                get: { mediaDownloadsEnabled },
                set: { enabled in
                    if enabled {
                        Task { await enableAndVerifyMedia() }
                    } else {
                        mediaDownloadsEnabled = false
                        mediaVerifiedVersion = ""
                        mediaStatus = .notSetUp
                    }
                }
            ))
            .disabled(mediaBusy)

            Text("Off by default. Turning this on downloads and verifies yt-dlp.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if mediaBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let message = mediaStatus.userMessage {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(message, systemImage: mediaStatus.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(mediaStatus.isReady ? .green : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .failed = mediaStatus {
                        Spacer(minLength: 8)
                        Button("Try Again") {
                            Task { await enableAndVerifyMedia() }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await syncMediaReadiness()
        }
    }

    @MainActor
    private func enableAndVerifyMedia() async {
        mediaBusy = true
        mediaStatus = .preparing
        let status = await manager.media.prepare()
        mediaStatus = status
        if case .ready(let version) = status {
            mediaDownloadsEnabled = true
            mediaVerifiedVersion = version
        } else {
            mediaDownloadsEnabled = false
            mediaVerifiedVersion = ""
        }
        mediaBusy = false
    }

    @MainActor
    private func syncMediaReadiness() async {
        guard !mediaBusy else { return }
        guard mediaDownloadsEnabled else {
            mediaStatus = .notSetUp
            return
        }
        let binaryInstalled = await manager.media.isBinaryInstalled
        if !binaryInstalled || mediaVerifiedVersion.isEmpty {
            mediaDownloadsEnabled = false
            mediaVerifiedVersion = ""
            mediaStatus = .notSetUp
        } else {
            mediaStatus = .ready(version: mediaVerifiedVersion)
        }
    }
    private func updateAI() {
        Task { await organizer.configureAI(enabled: aiEnabled, engine: aiEngine, ollamaModel: ollamaModel, cloudEndpoint: cloudEndpoint, cloudModel: cloudModel, cloudSnippet: cloudSnippet, cloudAutomatic: cloudAutomatic) }
    }
    private func refreshOllamaModelsIfNeeded() {
        guard aiEngine == AIEngineChoice.ollama.rawValue else { return }
        Task { detectedOllamaModels = await organizer.installedOllamaModels() }
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = manager.downloadDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await organizer.planner.enableNewArrivals(in: url)
                manager.downloadDirectory = url
            } catch {
                organizer.message = "Holen couldn’t read the selected folder or save its baseline."
            }
        }
    }
}
