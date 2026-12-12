import AppKit
import MDMCore
import StowOrganizer
import SwiftUI
import UserNotifications

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let defaultsKey = "appearanceMode"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum Trial {
    #if STOW_TRIAL
    static let enabled = true
    #else
    static let enabled = false
    #endif

    static func prepare() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Stow-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = root.appendingPathComponent("Downloads")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for (name, body) in [
            ("Weekend itinerary.txt", "Saturday • Train at 09:00\nSunday • Museum at 11:00"),
            ("Expenses.csv", "Item,Amount\nTrain,42\nLunch,18"),
            ("Palette.json", "{\"accent\":\"amber\"}"),
            ("Notes.md", "# Stow trial\nTry restoring this file after sorting.")
        ] {
            let url = folder.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -300)], ofItemAtPath: url.path)
        }
        return root
    }
}

@main
struct StowApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceMode = AppearanceMode.system.rawValue

    private var preferredScheme: ColorScheme? {
        (AppearanceMode(rawValue: appearanceMode) ?? .system).colorScheme
    }

    var body: some Scene {
        Window(Trial.enabled ? "Holen Trial" : "Holen", id: "main") {
            MainView()
                .safeAreaInset(edge: .top, spacing: 0) {
                    if Trial.enabled {
                        HStack {
                            Text("Trial").bold()
                            Text("Temporary files only. Each launch starts fresh.").foregroundStyle(.secondary)
                            Spacer()
                            Button("Show Files") { NSWorkspace.shared.open(delegate.manager.downloadDirectory) }
                            Button("Tidy Downloads…") { NotificationCenter.default.post(name: .showTidy, object: nil) }
                #if STOW_BETA
                Button("Show Inbox") { NSWorkspace.shared.open(delegate.manager.downloadDirectory) }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                #endif
                        }.padding(12).background(.bar)
                    }
                }
                .environment(delegate.manager)
                .environment(delegate.torrentManager)
                .environment(delegate.popups)
                .environment(delegate.organizer)
                .defaultAppStorage(delegate.defaults)
                .preferredColorScheme(preferredScheme)
                .frame(minWidth: Theme.Metrics.minWindowWidth, minHeight: Theme.Metrics.minWindowHeight)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add URL…") { NotificationCenter.default.post(name: .showAddURL, object: nil) }
                    .keyboardShortcut("n")
                Button("Tidy Downloads…") { NotificationCenter.default.post(name: .showTidy, object: nil) }
                Button("Pause or Resume Watching") { NotificationCenter.default.post(name: .toggleWatching, object: nil) }
            }
            // The window zooms to fill the screen under the menu bar; it never enters full screen.
            CommandGroup(replacing: .toolbar) {}
            CommandGroup(replacing: .undoRedo) {
                Button("Restore Last Moved File") { NotificationCenter.default.post(name: .undoLastMove, object: nil) }
                    .keyboardShortcut("z")
            }
        }
        MenuBarExtra {
            MenuBarPopover()
                .environment(delegate.manager)
                .environment(delegate.organizer)
                .defaultAppStorage(delegate.defaults)
                .preferredColorScheme(preferredScheme)
        } label: {
            MenuBarLabel().environment(delegate.manager)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView(authStore: delegate.authStore)
                .environment(delegate.manager)
                .environment(delegate.organizer)
                .defaultAppStorage(delegate.defaults)
                .preferredColorScheme(preferredScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager: DownloadManager
    let defaults: UserDefaults
    let isolatedTest: Bool
    let popups: Popups
    let authStore: BridgeAuthStore
    let safetyGate: SafetyGate
    let metadataStore: SourceMetadataStore
    let organizer: OrganizerModel
    let torrentManager: TorrentManager
    private var server: LocalServer?
    private var appliedIconAccent: StowAccentOption?

    override init() {
        let argument = ProcessInfo.processInfo.arguments.first { $0.hasPrefix("--stow-test-root=") }
        let requested = argument.map { URL(fileURLWithPath: String($0.dropFirst("--stow-test-root=".count))).standardizedFileURL.resolvingSymlinksInPath() }
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let testRoot = Trial.enabled ? (try! Trial.prepare()) : requested.flatMap { $0.path.hasPrefix(temp + "/") ? $0 : nil }
        if argument != nil && testRoot == nil {
            fatalError("The Stow test root must be inside the system temporary directory.")
        }
        let support = testRoot?.appendingPathComponent("Support") ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(StowCLIRunner.supportFolder)
        let defaults: UserDefaults
        if let testRoot {
            let suite = "com.siddhanth.stow.test." + testRoot.lastPathComponent
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let downloads = testRoot.appendingPathComponent("Downloads")
            try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            defaults.set(downloads.path, forKey: "downloadDirectory")
            defaults.set(true, forKey: "hasSeenWelcome")
        } else { defaults = .standard }
        #if STOW_BETA
        do {
            let inbox = support.appendingPathComponent("Inbox", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                guard try inbox.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                    fatalError("The beta inbox cannot be a shortcut.")
                }
            } catch { fatalError("Cannot create the beta inbox.") }
            defaults.set(inbox.path, forKey: "downloadDirectory")
            if testRoot != nil { defaults.set(false, forKey: "hasSeenWelcome") }
            defaults.set(false, forKey: OrganizerModel.watchDesktopKey)
        }
        #endif
        self.defaults = defaults
        self.isolatedTest = testRoot != nil
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let manager = MainActor.assumeIsolated { DownloadManager(supportDirectory: support, defaults: defaults) }
        self.manager = manager
        self.popups = MainActor.assumeIsolated { Popups(manager: manager) }
        self.authStore = BridgeAuthStore(supportDirectory: support)
        let safety = SafetyGate()
        self.safetyGate = safety
        let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
        self.metadataStore = metadata
        self.organizer = MainActor.assumeIsolated { OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: testRoot) }
        let torrentStagingRoot = support.appendingPathComponent(TorrentStagingPaths.appSupportStagingDirectoryName, isDirectory: true)
        let torrentEngine = SubprocessTorrentEngine(stagingRoot: torrentStagingRoot)
        self.torrentManager = MainActor.assumeIsolated {
            TorrentManager(
                engine: torrentEngine,
                stagingRoot: torrentStagingRoot,
                defaultDestinationDirectory: manager.downloadDirectory,
                safetyGate: safety
            )
        }
        super.init()
    }

    /// The Dock icon follows the chosen accent (amber, cobalt or spruce teal). The Finder icon stays amber.
    @MainActor private func applyAccentIcon() {
        let accent = StowAccentOption(rawValue: defaults.string(forKey: StowAccentOption.defaultsKey) ?? "") ?? .amber
        guard accent != appliedIconAccent, let image = StowAppIconArt.image(for: accent) else { return }
        appliedIconAccent = accent
        NSApp.applicationIconImage = image
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        guard keyPath == StowAccentOption.defaultsKey else { return super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context) }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.applyAccentIcon() } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            Theme.registerBundledFonts()
            applyAccentIcon()
            defaults.addObserver(self, forKeyPath: StowAccentOption.defaultsKey, options: [.new], context: nil)
            organizer.watchDesktop = defaults.bool(forKey: OrganizerModel.watchDesktopKey)
            torrentManager.start()
            Task { await organizer.recoverAndStart(manager: manager) }
            Task { await organizer.configureAI(enabled: defaults.bool(forKey: "aiSortingEnabled"), engine: defaults.string(forKey: "aiEngine") ?? "apple", ollamaModel: defaults.string(forKey: "aiOllamaModel") ?? "llama3.2", cloudEndpoint: defaults.string(forKey: "aiCloudEndpoint") ?? "", cloudModel: defaults.string(forKey: "aiCloudModel") ?? "", cloudSnippet: defaults.bool(forKey: "aiCloudSnippet")) }
        }
        let flightGate = safetyGate
        MainActor.assumeIsolated {
            manager.onInFlightStateChanged = { url, active in
                if active { await flightGate.registerInFlight(url: url) }
                else { await flightGate.unregisterInFlight(url: url) }
            }
        }
        if isolatedTest { return }
        if UserDefaults.standard.bool(forKey: SecureDNSProxy.enabledKey) {
            do {
                try SecureDNSProxy.shared.ensureStarted()
            } catch {
                NSLog("Stow: secure DNS relay failed to start: \(error)")
            }
        }

        let safetyGate = self.safetyGate
        let metadataStore = self.metadataStore
        let manager = self.manager
        let popups = self.popups

        let handler = ExtensionAPI.handler(
            for: manager,
            authStore: authStore,
            watchedRoots: {
                await MainActor.run { [manager.downloadDirectory] }
            },
            mediaEnabled: {
                MediaResolver.isEnabled
            },
            onAnnotate: { annotation in
                await metadataStore.annotate(
                    url: annotation.fileURL,
                    sourceApp: annotation.sourceApp,
                    sourceURLs: annotation.sourceURL.map { [$0] } ?? [],
                    tag: annotation.tag
                )
                if annotation.sourceURL != nil {
                    await safetyGate.markDownloadEvidence(for: annotation.fileURL)
                }
            },
            onHold: { fileURL, seconds in
                await safetyGate.hold(url: fileURL, duration: seconds)
            },
            onRequest: { request in
                popups.confirm(request)
            }
        )

        let server = LocalServer(authStore: authStore, handler: handler)
        do {
            try server.start()
        } catch {
            NSLog("Stow: local API failed to start: \(error)")
        }
        self.server = server
        ExtensionInstaller.syncBundledExtension()
        if MediaResolver.isEnabled {
            let media = manager.media
            Task.detached(priority: .utility) { await media.prepare() }
        }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        MainActor.assumeIsolated {
            manager.onFinished = { [popups] download in
                Task {
                    await metadataStore.annotate(
                        url: download.destination,
                        sourceApp: download.sourceApp,
                        sourceURLs: DownloadMetadataWriter.whereFromURLs(for: download.source),
                        tag: download.tag
                    )
                }
                popups.finished(download)
                guard Bundle.main.bundleIdentifier != nil, !UserDefaults.standard.bool(forKey: Popups.showCompleteKey) else { return }
                let content = UNMutableNotificationContent()
                content.title = "Download complete"
                content.body = download.fileName
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: download.id.uuidString, content: content, trigger: nil))
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        MainActor.assumeIsolated {
            manager.pauseAll()
            manager.save()
        }
    }
}

extension Notification.Name {
    static let showAddURL = Notification.Name("StowShowAddURL")
    static let showTidy = Notification.Name("StowShowTidy")
    static let undoLastMove = Notification.Name("StowUndoLastMove")
    static let toggleWatching = Notification.Name("StowToggleWatching")
}

enum ExtensionInstaller {
    static var installedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(StowCLIRunner.supportFolder).appendingPathComponent("Browser Extension")
    }

    /// Browsers load unpacked extensions by path, so keep a stable copy outside the app bundle.
    static func syncBundledExtension() {
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: installedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Preserve any existing extension folder and user changes inside it.
        guard !fm.fileExists(atPath: installedURL.path) else { return }
        try? fm.copyItem(at: bundled, to: installedURL)
    }
}
