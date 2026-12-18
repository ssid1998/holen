import AppKit
import HolenCore
import HolenAppSupport
import HolenOrganizer
import SwiftUI

struct SettingsView: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    let authStore: BridgeAuthStore
    @AppStorage(Popups.askBeforeDownloadKey) private var askBeforeDownload = true
    @AppStorage(Popups.showProgressKey) private var showProgress = true
    @AppStorage(Popups.showCompleteKey) private var showComplete = true
    @AppStorage(SecureDNSProxy.enabledKey) private var useSecureDNS = false
    @AppStorage(MediaResolver.enabledKey) private var mediaDownloadsEnabled = false
    @AppStorage(MediaResolver.verifiedVersionKey) private var mediaVerifiedVersion = ""
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceMode = AppearanceMode.system.rawValue
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue
    @AppStorage(OrganizerModel.watchDesktopKey) private var watchDesktop = false
    @AppStorage(OrganizerModel.aiSortingKey) private var aiEnabled = true
    @AppStorage(OrganizerModel.smartRenameKey) private var smartRenameEnabled = false
    @AppStorage(OrganizerModel.autoExtractArchivesKey) private var autoExtractEnabled = false
    @AppStorage(OrganizerModel.autoExtractTrashKey) private var autoExtractTrash = false
    @AppStorage(OrganizerModel.autoInstallDMGsKey) private var autoInstallEnabled = false
    @AppStorage(OrganizerModel.autoInstallTrashKey) private var autoInstallTrash = false
    @AppStorage(OrganizerModel.fileAgingEnabledKey) private var fileAgingEnabled = false
    @State private var dockEnabled = false
    @State private var dockBusy = false
    @State private var dockTurningOn = false
    @State private var dockMessage = ""
    @State private var dockCount = 0
    @State private var torrentMagnetInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentFileInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentBothDefault = false
    @State private var torrentSetting = false
    @State private var torrentFailed = false
    @State private var mediaStatus: MediaSetupStatus = .notSetUp
    @State private var mediaBusy = false
    @State private var showingUninstall = false
    @State private var mediaBinaryPresent = false

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            appearance.tabItem { Label("Appearance", systemImage: "paintpalette") }
            sorting.tabItem { Label("Sorting", systemImage: "folder") }
            browsers.disabled(organizer.isIsolated).tabItem { Label("Browsers & CLI", systemImage: "globe") }
            media.disabled(organizer.isIsolated).tabItem { Label("Media", systemImage: "play.rectangle") }
        }
        .frame(width: 620, height: 520)
        .onChange(of: aiEnabled) { _, enabled in
            Task { await organizer.configureAI(enabled: enabled) }
        }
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
                        #if HOLEN_BETA
                        Button("Show Inbox") { NSWorkspace.shared.open(manager.downloadDirectory) }
                        #else
                        Button("Choose…", action: chooseFolder).disabled(organizer.isIsolated)
                        #endif
                    }
                }
                #if !HOLEN_BETA
                Toggle("Also watch ~/Desktop", isOn: $watchDesktop)
                #endif
                Stepper("Connections per download: \(manager.connectionsPerDownload)", value: $manager.connectionsPerDownload, in: 1...16)
                Stepper("Simultaneous downloads: \(manager.maxActiveDownloads)", value: $manager.maxActiveDownloads, in: 1...8)
            }
            Section("Dock") {
                #if HOLEN_BETA
                Text("Drag sorted files from Recent Downloads in the menu bar. Your Dock stays unchanged.").font(.callout)
                #else
                Toggle("Show Holen in the Dock", isOn: Binding(get: { dockEnabled }, set: { enabled in
                    dockBusy = true
                    dockTurningOn = enabled
                    dockMessage = ""
                    Task {
                        do {
                            dockEnabled = try await organizer.setDockEnabled(enabled)
                            dockMessage = ""
                        } catch {
                            dockMessage = "Holen couldn't update the Dock, so your Dock is unchanged. Try again."
                            dockEnabled = await organizer.dockEnabled()
                        }
                        dockCount = await organizer.recentEntries().count
                        dockBusy = false
                    }
                })).disabled(dockBusy || organizer.isIsolated)
                Text("Your newest downloads in the Dock, even after they leave Downloads. Replaces the Downloads stack there; the Dock restarts briefly.")
                    .font(.callout).foregroundStyle(.secondary)
                if dockBusy {
                    Text(dockTurningOn ? "Updating the Dock…" : "Putting your Downloads stack back…")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !dockMessage.isEmpty {
                    Text(dockMessage).font(.callout).foregroundStyle(.secondary)
                } else if dockEnabled && dockCount > 0 {
                    Text("\(dockCount) \(dockCount == 1 ? "file" : "files") in Holen. New downloads appear here automatically.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                #endif
            }
            Section("Default apps") {
                if !torrentManager.isHelperAvailable {
                    Text("Torrents aren't available in this copy of Holen, so this can be skipped.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text("Magnet links")
                        Spacer()
                        Text("Opened by \(TorrentDefaultHandler.handlerLabel(torrentMagnetInfo, ownBundleID: TorrentDefaultHandler.ownBundleID))")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(".torrent files")
                        Spacer()
                        Text("Opened by \(TorrentDefaultHandler.handlerLabel(torrentFileInfo, ownBundleID: TorrentDefaultHandler.ownBundleID))")
                            .foregroundStyle(.secondary)
                    }
                    if torrentBothDefault {
                        Label("Holen is your default torrent app.", systemImage: "checkmark.circle.fill")
                        Text("Magnet links and .torrent files open in Holen, added paused.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button(torrentSetting ? "Setting…" : "Set Holen as default") { makeDefaultTorrentApp() }
                            .disabled(torrentSetting || organizer.isIsolated)
                            .accessibilityLabel("Set Holen as the default torrent app")
                        if torrentFailed {
                            Text("macOS wouldn't let Holen change this. Move Holen to your Applications folder, then try again.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Text("Torrents open paused until you press Resume.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Pop-ups") {
                Toggle("Ask before downloading", isOn: $askBeforeDownload)
                Toggle("Show progress when a download starts", isOn: $showProgress)
                Toggle("Show a completion dialog", isOn: $showComplete)
            }
            Section("Setup") {
                Button("Run Setup…") {
                    organizer.requestMainAction(.showOnboarding)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("Tidy Downloads…") {
                    organizer.requestMainAction(.showTidy)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Text("Existing subfolders are untouched. Browser downloads wait 5 s after finishing; script writes wait 120 s.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Uninstall") {
                Text("Remove Holen completely. Your Downloads Dock stack comes back, the app and its data are deleted, and each connected browser opens at its Extensions page so you can remove the Holen extension there — browsers only let you do that step yourself. The Safari extension is inside the app, so it goes away with it. Your files are never touched.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Uninstall Holen…", role: .destructive) { showingUninstall = true }
            }
        }.formStyle(.grouped).task {
            await refreshGeneralState()
        }
        .sheet(isPresented: $showingUninstall) {
            uninstallConfirmSheet
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshGeneralState() }
        }
    }

    private func refreshGeneralState() async {
        await torrentManager.refreshHelperAvailability()
        refreshTorrentDefaults()
        #if !HOLEN_BETA
        dockEnabled = await organizer.dockEnabled()
        dockCount = await organizer.recentEntries().count
        #endif
    }

    private var uninstallConfirmSheet: some View {
        let pairedRows = BrowserCatalog.resolveRows(installedBrowsers: BrowserCatalog.discoverInstalledBrowsers(), connections: authStore.allConnections())
            .filter { $0.state.isPaired }
        let connectedNames = pairedRows.map { $0.title }
        let searchRunning = pairedRows.contains { $0.installedBrowser?.browser.id == "com.officecommun.search" }
            && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.officecommun.search").isEmpty
        let browserPhrase = connectedNames.isEmpty ? "your connected browsers" : connectedNames.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 12) {
            Text("Uninstall Holen?").font(.headline)
            Text("Holen will restore your Downloads Dock stack, open \(browserPhrase) at the Extensions page, then quit and delete itself and its data (settings, extension copies, caches, Quick Action). Your downloaded files stay exactly where they are.")
                .fixedSize(horizontal: false, vertical: true)
            if !connectedNames.isEmpty {
                Text("Last step in each browser: remove Holen there. Chrome and Brave only let you remove extensions yourself.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if searchRunning {
                Text("Search is open right now: restart Search (or remove Holen in Search's Extensions list) so it drops from the toolbar.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { showingUninstall = false }
                Button("Uninstall Holen", role: .destructive) { performUninstall() }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func performUninstall() {
        showingUninstall = false
        HolenUninstaller.perform(
            organizer: organizer,
            authStore: authStore,
            appBundleURL: Bundle.main.bundleURL
        )
    }

    private func refreshTorrentDefaults() {
        torrentMagnetInfo = TorrentDefaultHandler.currentMagnetHandler()
        torrentFileInfo = TorrentDefaultHandler.currentTorrentHandler()
        torrentBothDefault = TorrentDefaultHandler.isDefaultNow()
    }

    private func makeDefaultTorrentApp() {
        torrentSetting = true
        torrentFailed = false
        Task {
            let outcome = await TorrentDefaultHandler.makeDefaultAndPoll()
            refreshTorrentDefaults()
            if !outcome.anySet && !torrentBothDefault { torrentFailed = true }
            torrentSetting = false
        }
    }
    private var appearance: some View {
        Form {
            Picker("Theme", selection: $appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in Text(mode.label).tag(mode.rawValue) }
            }
            Picker("Accent", selection: $accentOption) {
                ForEach(HolenAccentOption.allCases) { option in
                    HStack(spacing: 8) {
                        Circle().fill(Theme.accent(option, scheme: scheme)).frame(width: 10, height: 10)
                        Text(option.label)
                    }
                    .tag(option.rawValue)
                }
            }
            Section("Preview") {
                let selected = HolenAccentOption(rawValue: accentOption) ?? .amber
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
                SortingChoice(enabled: $aiEnabled)
                Toggle("Smart Rename for generic filenames", isOn: $smartRenameEnabled)
                    .onChange(of: smartRenameEnabled) { Task { await organizer.refreshPlannerConfiguration() } }
                Text("Off by default. When on, camera-style names like IMG_2041.jpg can be renamed from the file's content as they move. Filenames you chose yourself are never changed.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Preview Tidy lets you choose which existing files to move.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Automation (optional)") {
                Toggle("Auto-extract archives", isOn: $autoExtractEnabled)
                    .onChange(of: autoExtractEnabled) { Task { await organizer.runAutomationSweep() } }
                Text("When on, a downloaded archive is extracted into a new folder next to it as soon as it is sorted. Path-safety checks block anything that would escape that folder.")
                    .font(.callout).foregroundStyle(.secondary)
                if autoExtractEnabled {
                    Toggle("Move archive to Trash after extracting", isOn: $autoExtractTrash)
                    Text("Extraction always lands in a new folder next to the archive, with path-safety checks.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Auto-install apps from DMGs", isOn: $autoInstallEnabled)
                    .onChange(of: autoInstallEnabled) { Task { await organizer.runAutomationSweep() } }
                Text("When on, a downloaded DMG opens read-only, its app is copied to /Applications, and the disk image is ejected. Apps already installed or currently running are never overwritten.")
                    .font(.callout).foregroundStyle(.secondary)
                if autoInstallEnabled {
                    Toggle("Move DMG to Trash after installing", isOn: $autoInstallTrash)
                }
            }
            Section("File aging (optional)") {
                Toggle("Move stale files automatically", isOn: $fileAgingEnabled)
                    .onChange(of: fileAgingEnabled) { Task { await organizer.runAutomationSweep() } }
                Text("Off by default. Each rule watches one folder under Downloads; files not touched for the chosen days are moved to Archive or to Trash. Trash always means macOS Trash, never a permanent delete.")
                    .font(.callout).foregroundStyle(.secondary)
                if fileAgingEnabled {
                    ForEach(Array(organizer.agingRules.enumerated()), id: \.offset) { index, rule in
                        HStack(spacing: 10) {
                            TextField("Folder", text: Binding(
                                get: { rule.folder },
                                set: { newValue in updateAgingRule(at: index) { $0.folder = newValue } }
                            )).frame(width: 130)
                            Stepper("After \(rule.untouchedDays) days", value: Binding(
                                get: { rule.untouchedDays },
                                set: { newValue in updateAgingRule(at: index) { $0.untouchedDays = newValue } }
                            ), in: 1...365, step: 1).frame(width: 180)
                            Picker("Action", selection: Binding(
                                get: { rule.action },
                                set: { newValue in updateAgingRule(at: index) { $0.action = newValue } }
                            )) {
                                ForEach(CategoryAgingRule.Action.allCases, id: \.self) { action in
                                    Text(action.label).tag(action)
                                }
                            }.labelsHidden().frame(width: 160)
                            Button("Remove") { removeAgingRule(at: index) }
                        }
                    }
                    Button("Add Aging Rule") { addAgingRule() }
                }
            }
        }.formStyle(.grouped)
    }

    private func updateAgingRule(at index: Int, _ modify: (inout CategoryAgingRule) -> Void) {
        var rules = organizer.agingRules
        guard rules.indices.contains(index) else { return }
        modify(&rules[index])
        organizer.saveAgingRules(rules)
    }

    private func addAgingRule() {
        organizer.saveAgingRules(organizer.agingRules + [CategoryAgingRule(folder: "Documents", untouchedDays: 60, action: .archive)])
    }

    private func removeAgingRule(at index: Int) {
        var rules = organizer.agingRules
        guard rules.indices.contains(index) else { return }
        rules.remove(at: index)
        organizer.saveAgingRules(rules)
    }

    private var browsers: some View {
        Form {
            Section("Browser extension") {
                if !organizer.isIsolated { BrowserSetupView(authStore: authStore) }
            }
            Section("Command line") {
                Text("Use the bundled holen helper to start downloads or annotate and hold files.").font(.callout)
                Button("Show CLI Helper") {
                    let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/holen")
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
            Toggle("Enable video and audio downloads", isOn: Binding(
                get: { mediaDownloadsEnabled },
                set: { enabled in
                    if enabled {
                        Task { await enableAndVerifyMedia() }
                    } else {
                        mediaDownloadsEnabled = false
                        mediaVerifiedVersion = ""
                        mediaStatus = .notSetUp
                        mediaBinaryPresent = false
                    }
                }
            ))
            .disabled(mediaBusy)

            Text("Off by default. Turning this on prepares and verifies the media helper (using an existing yt-dlp if installed).")
                .font(.callout)
                .foregroundStyle(.secondary)

            MediaSetupStatusView(
                status: mediaBusy ? .preparing : mediaStatus,
                binaryPresent: mediaBinaryPresent,
                showRetryInline: !mediaBusy
            ) {
                Task { await enableAndVerifyMedia() }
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
        mediaBinaryPresent = await manager.media.hasInstalledFallbackBinary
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
        let binaryInstalled = await manager.media.isBinaryInstalled
        mediaBinaryPresent = await manager.media.hasInstalledFallbackBinary
        guard mediaDownloadsEnabled else {
            mediaStatus = .notSetUp
            return
        }
        if !binaryInstalled || mediaVerifiedVersion.isEmpty {
            mediaDownloadsEnabled = false
            mediaVerifiedVersion = ""
            mediaStatus = .notSetUp
        } else {
            mediaStatus = .ready(version: mediaVerifiedVersion)
        }
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = manager.downloadDirectory
        panel.title = "Choose Downloads Folder"
        NSApp.activate(ignoringOtherApps: true)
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

struct SortingChoice: View {
    @Binding var enabled: Bool

    var body: some View {
        Toggle("Use Apple Intelligence for sorting", isOn: $enabled)
        Text(detail).font(.callout).foregroundStyle(.secondary)
    }

    private var detail: String {
        guard enabled else { return "Holen sorts new downloads using offline rules." }
        guard AppleClassificationEngine.isAvailable else {
            return "Apple Intelligence is unavailable. Holen uses offline rules."
        }
        return "Holen uses file names and short text excerpts on this Mac to sort new downloads."
    }
}

@MainActor
enum HolenUninstaller {
    static func perform(
        organizer: OrganizerModel,
        authStore: BridgeAuthStore,
        appBundleURL: URL?
    ) {
        Task {
            // Restore the original Downloads Dock stack while the app
            // (and its saved original tile) is still here to do it.
            // Uninstall uses the forced cleanup: every Holen tile
            // (current and legacy paths) must go, and the original
            // Downloads tile must come back when one was saved.
            do {
                try await organizer.disableDockForUninstall()
            } catch {
                _ = try? await organizer.setDockEnabled(false)
            }

            // Remove Holen from Search's installed.json registry as well as
            // deleting its unpacked extension folder in the cleanup script.
            let searchRoot = ExtensionInstaller.searchExtensionsURL
            let searchFolders = BundledExtension.holenExtensionFolders(in: searchRoot)
            let searchIDs = Set(searchFolders.map(\.lastPathComponent))
            BundledExtension.removeHolenFromSearchRegistry(in: searchRoot, removedFolderIDs: searchIDs)

            // Chromium browsers only let the user remove extensions, so
            // open each connected browser's Extensions page for that step.
            for row in BrowserCatalog.resolveRows(installedBrowsers: BrowserCatalog.discoverInstalledBrowsers(), connections: authStore.allConnections()) where row.state.isPaired {
                guard let installed = row.installedBrowser,
                      let page = installed.browser.extensionsPage,
                      let url = URL(string: page) else { continue }
                NSWorkspace.shared.open([url], withApplicationAt: installed.appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
            }

            // Detached cleanup deletes the app bundle and Holen's data
            // after this process exits. The Safari extension lives
            // inside the app bundle and is removed with it.
            let plan = UninstallPlan.make(
                home: FileManager.default.homeDirectoryForCurrentUser,
                appBundleURL: appBundleURL,
                supportFolderName: HolenCLIRunner.supportFolder,
                searchExtensionsRoot: searchRoot,
                bundleID: Bundle.main.bundleIdentifier ?? "com.siddhanth.holen",
                legacySupportFolderNames: ["Stow"]
            )
            let scriptURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("holen-uninstall-\(UUID().uuidString).sh")
            try? plan.shellScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            process.arguments = ["/bin/sh", scriptURL.path]
            try? process.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSApp.terminate(nil)
            }
        }
    }
}
