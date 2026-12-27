import AppKit
import HolenCore
import os
import HolenAppSupport
import HolenOrganizer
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

/// Live appearance preference backed by the *same* defaults suite Settings
/// writes to (`AppDelegate.defaults`). The App-level `@AppStorage` read
/// `UserDefaults.standard`, which silently diverged in isolated test mode
/// (Settings wrote the suite, the app read standard, windows stayed Dark).
@MainActor @Observable
final class AppearancePreference {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var changeObserver: NSObjectProtocol?
    private(set) var rawValue: String

    var mode: AppearanceMode { AppearanceMode(rawValue: rawValue) ?? .system }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.rawValue = defaults.string(forKey: AppearanceMode.defaultsKey) ?? AppearanceMode.system.rawValue
        changeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    private func refresh() {
        let value = defaults.string(forKey: AppearanceMode.defaultsKey) ?? AppearanceMode.system.rawValue
        if value != rawValue { rawValue = value }
    }
}

enum Trial {
    #if HOLEN_TRIAL
    static let enabled = true
    #else
    static let enabled = false
    #endif

    static func prepare() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Holen-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = root.appendingPathComponent("Downloads")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for (name, body) in [
            ("Weekend itinerary.txt", "Saturday • Train at 09:00\nSunday • Museum at 11:00"),
            ("Expenses.csv", "Item,Amount\nTrain,42\nLunch,18"),
            ("Palette.json", "{\"accent\":\"amber\"}"),
            ("Notes.md", "# Holen trial\nTry restoring this file after sorting.")
        ] {
            let url = folder.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -300)], ofItemAtPath: url.path)
        }
        return root
    }
}

@main
struct HolenApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    private var preferredScheme: ColorScheme? {
        delegate.appearance.mode.colorScheme
    }

    var body: some Scene {
        Window(Trial.enabled ? "Holen Trial" : "Holen", id: "main") {
            MainView(authStore: delegate.authStore)
                .environment(delegate.manager)
                .environment(delegate.torrentManager)
                .environment(delegate.popups)
                .environment(delegate.organizer)
                .defaultAppStorage(delegate.defaults)
                .preferredColorScheme(preferredScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 680)
        .commands {
            // Holen is a menu-bar app: Cmd+Q closes the window and keeps Holen
            // running in the background. The full quit lives in the app menu
            // as "Quit Holen" (Option+Command+Q) and in the menu-bar dropdown.
            CommandGroup(replacing: .appTermination) {
                Button("Close Window") { delegate.hideFromUser() }
                    .keyboardShortcut("q", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                Button("Quit Holen") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .newItem) {
                Button("Add URL…") { NotificationCenter.default.post(name: .showAddURL, object: nil) }
                    .keyboardShortcut("n")
                Button("Tidy Downloads…") { NotificationCenter.default.post(name: .showTidy, object: nil) }
                Button("Pause or Resume Watching") { NotificationCenter.default.post(name: .toggleWatching, object: nil) }
            }
            // The window zooms to fill the screen under the menu bar; it never enters full screen.
            CommandGroup(replacing: .toolbar) {}
            // Standard Undo/Redo (Cmd+Z / Cmd+Shift+Z) stays with the text
            // responder chain: Holen's file restore lives beside it on
            // Cmd+Option+Z so editing a field never restores a file instead.
            CommandGroup(after: .undoRedo) {
                Button("Restore Last File") { NotificationCenter.default.post(name: .undoLastMove, object: nil) }
                    .keyboardShortcut("z", modifiers: [.command, .option])
            }
        }
        Settings {
            SettingsView(authStore: delegate.authStore)
                .environment(delegate.manager)
                .environment(delegate.organizer)
                .environment(delegate.torrentManager)
                .defaultAppStorage(delegate.defaults)
                .preferredColorScheme(preferredScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager: DownloadManager
    let defaults: UserDefaults
    let appearance: AppearancePreference
    let isolatedTest: Bool
    private var seenSettingsWindowIDs: Set<ObjectIdentifier> = []
    private var settingsPlacementPending = false
    let popups: Popups
    let authStore: BridgeAuthStore
    let safetyGate: SafetyGate
    let metadataStore: SourceMetadataStore
    let organizer: OrganizerModel
    let torrentManager: TorrentManager
    private var server: LocalServer?
    private var statusItem: NSStatusItem?
    private var recentPopover: NSPopover?
    private var statusMenu: NSMenu?
    private var appliedIconAccent: HolenAccentOption?
    private var bundleTrashSource: DispatchSourceFileSystemObject?
    private var bundleTrashPrompted = false

    override init() {
        let argument = ProcessInfo.processInfo.arguments.first { $0.hasPrefix("--holen-test-root=") }
        let requested = argument.map { URL(fileURLWithPath: String($0.dropFirst("--holen-test-root=".count))).standardizedFileURL.resolvingSymlinksInPath() }
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let testRoot = Trial.enabled ? (try! Trial.prepare()) : requested.flatMap { $0.path.hasPrefix(temp + "/") ? $0 : nil }
        if argument != nil && testRoot == nil {
            fatalError("The Holen test root must be inside the system temporary directory.")
        }
        let support = testRoot?.appendingPathComponent("Support") ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(HolenCLIRunner.supportFolder)
        let defaults: UserDefaults
        if let testRoot {
            let suite = "com.siddhanth.holen.test." + testRoot.lastPathComponent
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let downloads = testRoot.appendingPathComponent("Downloads")
            try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            defaults.set(downloads.path, forKey: "downloadDirectory")
        } else { defaults = .standard }
        #if HOLEN_BETA
        do {
            let inbox = support.appendingPathComponent("Inbox", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
                guard try inbox.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                    fatalError("The beta inbox cannot be a shortcut.")
                }
            } catch { fatalError("Cannot create the beta inbox.") }
            defaults.set(inbox.path, forKey: "downloadDirectory")
            defaults.set(false, forKey: OrganizerModel.watchDesktopKey)
        }
        #endif
        defaults.register(defaults: [OrganizerModel.aiSortingKey: true])
        self.defaults = defaults
        self.appearance = MainActor.assumeIsolated { AppearancePreference(defaults: defaults) }
        self.isolatedTest = testRoot != nil
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let manager = MainActor.assumeIsolated { DownloadManager(supportDirectory: support, defaults: defaults) }
        self.manager = manager
        self.popups = MainActor.assumeIsolated { Popups(manager: manager, defaults: defaults) }
        self.authStore = BridgeAuthStore(supportDirectory: support)
        let safety = SafetyGate()
        self.safetyGate = safety
        let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
        self.metadataStore = metadata
        self.organizer = MainActor.assumeIsolated { OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: testRoot, defaults: defaults) }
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
        let accent = HolenAccentOption(rawValue: defaults.string(forKey: HolenAccentOption.defaultsKey) ?? "") ?? .amber
        guard accent != appliedIconAccent, let image = HolenAppIconArt.image(for: accent) else { return }
        appliedIconAccent = accent
        NSApp.applicationIconImage = image
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        guard keyPath == HolenAccentOption.defaultsKey else { return super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context) }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.applyAccentIcon() } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(settingsWindowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsWindowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsOpenRequested), name: .openSettingsRequested, object: nil)
        MainActor.assumeIsolated {
            Theme.registerBundledFonts()
            applyAccentIcon()
            defaults.addObserver(self, forKeyPath: HolenAccentOption.defaultsKey, options: [.new], context: nil)
            organizer.watchDesktop = defaults.bool(forKey: OrganizerModel.watchDesktopKey)
            organizer.onboardingComplete = defaults.bool(forKey: OrganizerModel.onboardingKey)
            torrentManager.start()
            organizer.onWatchedRootsChanged = { [torrentManager] roots in
                torrentManager.setAutoImportRoots(roots)
            }
            // Recent-link recovery runs inside recoverAndStart (journal +
            // finished downloads, no tracked-path pruning, so watcher-
            // sorted files keep their entries). Nothing to do here.
            Task {
                await organizer.configureAI(enabled: defaults.bool(forKey: OrganizerModel.aiSortingKey))
                await organizer.recoverAndStart(manager: manager)
            }
            if !isolatedTest {
                setupStatusItem()
                watchAppBundleForTrash()
                migrateOffNativeDockStackIfNeeded()
            }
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
                NSLog("Holen: secure DNS relay failed to start: \(error)")
            }
        }

        let safetyGate = self.safetyGate
        let metadataStore = self.metadataStore
        let manager = self.manager
        let popups = self.popups
        let popupDefaults = defaults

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
            NSLog("Holen: local API failed to start: \(error)")
        }
        self.server = server
        ExtensionInstaller.syncBundledExtension()
        if MediaResolver.isEnabled {
            let media = manager.media
            Task.detached(priority: .utility) {
                let installed = await media.isBinaryInstalled
                let verified = UserDefaults.standard.string(forKey: MediaResolver.verifiedVersionKey) ?? ""
                if !installed || verified.isEmpty {
                    UserDefaults.standard.set(false, forKey: MediaResolver.enabledKey)
                }
            }
        }
        MainActor.assumeIsolated {
            // Files the watcher sorts (browser downloads that bypassed
            // capture, e.g. JS-triggered ones) get the same completion
            // announcement as Holen-managed downloads.
            organizer.onAutoSorted = { [popups, popupDefaults] url in
                var download = Download(source: .direct(url, referrer: nil), fileName: url.lastPathComponent, directory: url.deletingLastPathComponent())
                download.status = .completed
                popups.finished(download)
                guard Bundle.main.bundleIdentifier != nil, !popupDefaults.bool(forKey: Popups.showCompleteKey) else { return }
                let content = UNMutableNotificationContent()
                content.title = "Download complete"
                content.body = download.fileName
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: download.id.uuidString, content: content, trigger: nil))
            }
            manager.onFinished = { [popups, popupDefaults] download in
                Task {
                    await metadataStore.annotate(
                        url: download.destination,
                        sourceApp: download.sourceApp,
                        sourceURLs: DownloadMetadataWriter.whereFromURLs(for: download.source),
                        tag: download.tag
                    )
                }
                Task { try? await self.organizer.recent.add(originalURL: download.destination) }
                popups.finished(download)
                guard Bundle.main.bundleIdentifier != nil, !popupDefaults.bool(forKey: Popups.showCompleteKey) else { return }
                let content = UNMutableNotificationContent()
                content.title = "Download complete"
                content.body = download.fileName
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: download.id.uuidString, content: content, trigger: nil))
            }
        }
    }

    // MARK: - Settings window placement (multi-display)

    /// Toolbar/popover Settings opens post `.openSettingsRequested` first;
    /// the next Settings key-window event then centers Settings on the
    /// screen hosting the Holen main window. First-ever opens center too;
    /// later plain focuses of an existing, user-moved Settings stay put.
    @objc private func settingsOpenRequested() { settingsPlacementPending = true }

    @objc private func settingsWindowBecameKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, Self.isSettingsWindow(window) else { return }
        let id = ObjectIdentifier(window)
        let isNew = !seenSettingsWindowIDs.contains(id)
        seenSettingsWindowIDs.insert(id)
        guard isNew || settingsPlacementPending else { return }
        settingsPlacementPending = false
        DispatchQueue.main.async { [weak self] in self?.centerSettingsWindow(window) }
    }

    @objc private func settingsWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        seenSettingsWindowIDs.remove(ObjectIdentifier(window))
    }

    private static func isSettingsWindow(_ window: NSWindow) -> Bool {
        let titles: Set<String> = ["Settings", "General", "Appearance", "Sorting", "Browsers & CLI", "Media"]
        if titles.contains(window.title) { return true }
        if let identifier = window.identifier?.rawValue, identifier.localizedCaseInsensitiveContains("settings") { return true }
        if let controller = window.contentViewController,
           String(describing: type(of: controller)).contains("SettingsView") { return true }
        return false
    }

    private func centerSettingsWindow(_ window: NSWindow) {
        let mainTitle = Trial.enabled ? "Holen Trial" : "Holen"
        let candidates = NSApp.windows.filter { $0.title == mainTitle && $0 !== window }
        let reference = candidates.first(where: \.isKeyWindow) ?? candidates.first(where: \.isVisible) ?? candidates.first
        guard let screen = reference?.screen ?? NSScreen.main else { return }
        window.setFrame(WindowPlacement.centeredFrame(size: window.frame.size, in: screen.visibleFrame), display: true)
    }

    /// Magnet links and .torrent files opened from the browser/Finder
    /// (when Holen is the default torrent handler) are added PAUSED,
    /// matching the auto-pickup safety rule: nothing downloads until
    /// the user presses Resume in Torrents.
    func application(_ app: NSApplication, open urls: [URL]) {
        let torrentURLs = urls.filter { $0.scheme == TorrentDefaultHandler.magnetScheme || $0.pathExtension.lowercased() == "torrent" }
        // Ordinary files opened in Holen (Finder Quick Action via the
        // `holen://open-file?path=` scheme, or `open -a Holen <file>`):
        // front the downloads list with the matching downloads selected.
        var filePaths: [String] = []
        for url in urls where !torrentURLs.contains(url) {
            if url.isFileURL {
                filePaths.append(url.path)
            } else if url.scheme == "holen", url.host == "open-file",
                      let encoded = url.query?.split(separator: "=", maxSplits: 1).last,
                      let path = String(encoded).removingPercentEncoding {
                filePaths.append(path)
            }
        }
        guard !torrentURLs.isEmpty || !filePaths.isEmpty else { return }
        let manager = torrentManager
        for url in torrentURLs {
            if url.scheme == TorrentDefaultHandler.magnetScheme {
                Task {
                    if let task = try? await manager.addMagnet(url.absoluteString, startPaused: true) {
                        manager.lastOpenedTaskID = task.id
                    }
                }
            } else {
                Task {
                    if let task = try? await manager.addTorrentFile(url, startPaused: true) {
                        manager.lastOpenedTaskID = task.id
                    }
                }
            }
        }
        MainActor.assumeIsolated {
            if torrentURLs.isEmpty {
                organizer.requestMainAction(.selectDownloads(paths: filePaths))
            } else {
                organizer.requestMainAction(.showTorrents)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.level == .normal && $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Cmd+Q ("Close Window" in the app menu) hides every window and puts Holen
    /// in the background; the bridge, watcher and downloads keep running and the
    /// menu-bar item shows Holen is alive.
    func hideFromUser() {
        MainActor.assumeIsolated { NSApp.hide(nil) }
    }

    /// Fronts the main window: used by the menu-bar icon click and by reopen.
    /// The unhide matters: a status-item click can arrive while the hidden
    /// (Cmd+Q) app is inactive, and activating alone leaves its windows
    /// behind the frontmost app.
    func showMainWindow() {
        MainActor.assumeIsolated {
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            let title = Trial.enabled ? "Holen Trial" : "Holen"
            if let window = NSApp.windows.first(where: { $0.title == title }) {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Menu-bar presence: just the needle icon, plus the total download
    /// speed beside it while downloads are active. Left-clicking opens the
    /// custom Recent Downloads popover; right-clicking shows the quick menu.
    @MainActor private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }
        let renderer = ImageRenderer(content: HolenMarkShape().fill(.black).frame(width: 18, height: 16).padding(1))
        renderer.scale = 4
        let mark = renderer.nsImage ?? NSImage()
        mark.isTemplate = true
        button.image = mark
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        button.toolTip = "Holen"
        button.setAccessibilityLabel("Holen Recent Downloads")
        button.target = self
        button.action = #selector(statusItemButtonClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open Holen", action: #selector(statusItemClicked), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let downloadsItem = NSMenuItem(title: "Open Downloads", action: #selector(openDownloadsFromMenu), keyEquivalent: "")
        downloadsItem.target = self
        menu.addItem(downloadsItem)
        let settingsItem = NSMenuItem(title: "Settings", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Holen", action: #selector(quitHolenFromMenu), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command, .option]
        quitItem.target = self
        menu.addItem(quitItem)
        statusMenu = menu

        statusItem = item
        updateStatusSpeed()
        trackStatusSpeed()
    }

    @MainActor @objc private func statusItemButtonClicked(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            closeRecentPopover()
            guard let item = statusItem, let menu = statusMenu else { return }
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
            return
        }
        toggleRecentPopover(relativeTo: sender)
    }

    @MainActor private func toggleRecentPopover(relativeTo button: NSStatusBarButton) {
        if let popover = recentPopover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let popover = recentPopover ?? NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let view = RecentDownloadsPopoverView(
            manager: manager,
            organizer: organizer,
            downloadsDirectory: downloadsDir,
            onOpenDownloads: { [weak self] in self?.openDownloadsFromMenu() },
            onOpenHolen: { [weak self] in self?.showMainWindow() },
            onOpenSettings: { [weak self] in self?.openSettingsFromMenu() },
            onQuit: { [weak self] in self?.quitHolenFromMenu() },
            onDismiss: { [weak self] in self?.closeRecentPopover() }
        )
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        recentPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: false)
    }

    @MainActor private func closeRecentPopover() {
        recentPopover?.performClose(nil)
    }

    @objc private func openDownloadsFromMenu() {
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        NSWorkspace.shared.open(downloadsDir)
    }

    /// One-time migration off the native Dock folder stack to the custom
    /// Recent Downloads menu-bar popover: cleanly removes any Holen Dock
    /// tile and restores the original Downloads stack when present.
    @MainActor private func migrateOffNativeDockStackIfNeeded() {
        let key = "migratedToRecentPopover_v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let org = organizer
        Task {
            do {
                try await org.disableDockForUninstall()
                UserDefaults.standard.set(true, forKey: key)
            } catch {
                Self.menuLog.error("Dock stack migration failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func statusItemClicked() {
        showMainWindow()
    }

    private static let menuLog = Logger(subsystem: "com.siddhanth.holen", category: "menu")

    @objc private func openSettingsFromMenu() {
        Self.menuLog.notice("menu Settings chosen")
        // Same path as the toolbar gear, via MainView itself: placement
        // flag first, then MainView opens the Settings scene. The main
        // window fronts first because the scene only reliably opens when
        // the app is active with a key window (verified live: from a
        // background menu-bar click, both a raw `showSettingsWindow:`
        // action and a bare openSettings() call silently no-op). The
        // async send stays as a fallback for when the main window is
        // closed and MainView is not listening.
        NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
        showMainWindow()
        NotificationCenter.default.post(name: .showSettings, object: nil)
        DispatchQueue.main.async {
            NSApp.sendAction(Selector("showSettingsWindow:"), to: nil, from: nil)
        }
    }

    @objc private func quitHolenFromMenu() {
        // Full quit (downloads pause + save in applicationWillTerminate),
        // unlike Cmd+Q which only closes the window to the background.
        NSApp.terminate(nil)
    }

    @MainActor private func trackStatusSpeed() {
        withObservationTracking {
            _ = manager.live.values.reduce(0.0) { $0 + $1.speed }
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusSpeed()
                self.trackStatusSpeed()
            }
        }
    }

    @MainActor private func updateStatusSpeed() {
        let speed = manager.live.values.reduce(0.0) { $0 + $1.speed }
        statusItem?.button?.title = speed > 1 ? Format.speed(speed) : ""
    }

    /// Reopening Holen (for example from Finder while it runs in the background)
    /// fronts the main window instead of launching a second copy.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag { return true }
        showMainWindow()
        return false
    }

    /// Watches Holen's own `.app` bundle while running so dragging it to Trash
    /// offers to restore the Downloads Dock folder and finish uninstalling.
    @MainActor private func watchAppBundleForTrash() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return }
        let originalPath = bundleURL.path
        let fd = open(originalPath, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.bundleTrashPrompted else { return }
            self.bundleTrashSource?.cancel()
            self.bundleTrashSource = nil
            // Wait briefly so an in-place app update does not false-trigger.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.bundleTrashPrompted else { return }
                guard !FileManager.default.fileExists(atPath: originalPath) else {
                    self.watchAppBundleForTrash()
                    return
                }
                self.bundleTrashPrompted = true
                self.promptFinishUninstallAfterTrash()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        bundleTrashSource = source
        source.resume()
    }

    @MainActor private func promptFinishUninstallAfterTrash() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Holen was moved out of Applications"
        alert.informativeText = "Restore your Downloads Dock folder and remove Holen’s remaining data and Search extension? Your downloaded files stay untouched."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restore Dock & Finish Uninstall")
        alert.addButton(withTitle: "Keep Running")
        if alert.runModal() == .alertFirstButtonReturn {
            HolenUninstaller.perform(
                organizer: organizer,
                authStore: authStore,
                appBundleURL: nil
            )
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        MainActor.assumeIsolated {
            manager.pauseAll()
            manager.save()
        }
    }
}

extension Notification.Name {
    static let showAddURL = Notification.Name("HolenShowAddURL")
    static let showTidy = Notification.Name("HolenShowTidy")
    static let showOnboarding = Notification.Name("HolenShowOnboarding")
    static let undoLastMove = Notification.Name("HolenUndoLastMove")
    static let openSettingsRequested = Notification.Name("HolenOpenSettings")
    static let showSettings = Notification.Name("HolenShowSettings")
    static let toggleWatching = Notification.Name("HolenToggleWatching")
}

enum ExtensionInstaller {
    static var installedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(HolenCLIRunner.supportFolder).appendingPathComponent("Browser Extension")
    }

    /// Browsers load unpacked extensions by path, so keep a stable copy outside the app bundle.
    /// Search keeps its own load-time copy of the extension, so refresh that copy too.
    static var searchExtensionsURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Search").appendingPathComponent("Extensions")
    }

    static func syncBundledExtension() {
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        do {
            try BundledExtension.sync(from: bundled, to: installedURL, searchExtensionsRoot: searchExtensionsURL)
        } catch {
            NSLog("Holen: could not refresh the browser extension: \(error.localizedDescription)")
        }
    }
}
