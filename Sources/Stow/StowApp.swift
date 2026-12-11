import AppKit
import MDMCore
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

@main
struct StowApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceMode = AppearanceMode.system.rawValue

    private var preferredScheme: ColorScheme? {
        (AppearanceMode(rawValue: appearanceMode) ?? .system).colorScheme
    }

    var body: some Scene {
        Window("Stow", id: "main") {
            MainView()
                .environment(delegate.manager)
                .environment(delegate.popups)
                .preferredColorScheme(preferredScheme)
                .frame(minWidth: 820, minHeight: 440)
        }
        .defaultSize(width: 1180, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add URL…") { NotificationCenter.default.post(name: .showAddURL, object: nil) }
                    .keyboardShortcut("n")
            }
        }
        MenuBarExtra {
            MenuBarPopover()
                .environment(delegate.manager)
                .preferredColorScheme(preferredScheme)
        } label: {
            MenuBarLabel().environment(delegate.manager)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView()
                .environment(delegate.manager)
                .preferredColorScheme(preferredScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager: DownloadManager
    let popups: Popups
    private var server: LocalServer?

    override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stow")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let manager = MainActor.assumeIsolated { DownloadManager(supportDirectory: support) }
        self.manager = manager
        popups = MainActor.assumeIsolated { Popups(manager: manager) }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.bool(forKey: SecureDNSProxy.enabledKey) {
            do {
                try SecureDNSProxy.shared.ensureStarted()
            } catch {
                NSLog("Stow: secure DNS relay failed to start: \(error)")
            }
        }
        let popups = popups
        let server = LocalServer(handler: ExtensionAPI.handler(for: manager) { request in
            popups.confirm(request)
        })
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
        manager.onFinished = { [popups] download in
            popups.finished(download)
            guard Bundle.main.bundleIdentifier != nil, !UserDefaults.standard.bool(forKey: Popups.showCompleteKey) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Download complete"
            content.body = download.fileName
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: download.id.uuidString, content: content, trigger: nil))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            manager.pauseAll()
            manager.save()
        }
    }
}

extension Notification.Name {
    static let showAddURL = Notification.Name("StowShowAddURL")
}

enum ExtensionInstaller {
    static var installedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stow/Browser Extension")
    }

    /// Browsers load unpacked extensions by path, so keep a stable copy outside the app bundle.
    static func syncBundledExtension() {
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: installedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: installedURL)
        try? fm.copyItem(at: bundled, to: installedURL)
    }
}
