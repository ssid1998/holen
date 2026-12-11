import AppKit
import MDMCore
import SwiftUI
import UserNotifications

@main
struct MDMApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("MDM", id: "main") {
            MainView()
                .environment(delegate.manager)
                .environment(delegate.popups)
                .preferredColorScheme(.light)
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
            MenuBarPopover().environment(delegate.manager)
        } label: {
            MenuBarLabel().environment(delegate.manager)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView().environment(delegate.manager)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager: DownloadManager
    let popups: Popups
    private var server: LocalServer?

    override init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MDM")
        Self.migrateFromHaul(to: support)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let manager = MainActor.assumeIsolated { DownloadManager(supportDirectory: support) }
        self.manager = manager
        popups = MainActor.assumeIsolated { Popups(manager: manager) }
        super.init()
    }

    /// The app was called Haul before. Bring its downloads list, parts, yt-dlp, and settings over once.
    private static func migrateFromHaul(to support: URL) {
        let fm = FileManager.default
        let old = support.deletingLastPathComponent().appendingPathComponent("Haul")
        if !fm.fileExists(atPath: support.path), fm.fileExists(atPath: old.path) {
            try? fm.moveItem(at: old, to: support)
        }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedFromHaul"), let previous = UserDefaults(suiteName: "com.rizaardiyanto.haul") else { return }
        for key in ["downloadDirectory", "connectionsPerDownload", "maxActiveDownloads", "showDownloadFileInfo",
                    "showProgressWindow", "showDownloadComplete", "useSecureDNS"] {
            if let value = previous.object(forKey: key) { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: "migratedFromHaul")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try SecureDNSProxy.shared.start()
        } catch {
            NSLog("MDM: secure DNS relay failed to start: \(error)")
        }
        let popups = popups
        let server = LocalServer(handler: ExtensionAPI.handler(for: manager) { request in
            popups.confirm(request)
        })
        do {
            try server.start()
        } catch {
            NSLog("MDM: local API failed to start: \(error)")
        }
        self.server = server
        ExtensionInstaller.syncBundledExtension()
        let media = manager.media
        Task.detached(priority: .utility) { await media.prepare() }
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
    static let showAddURL = Notification.Name("MDMShowAddURL")
}

enum ExtensionInstaller {
    static var installedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MDM/Browser Extension")
    }

    /// Browsers load unpacked extensions by path, so keep a stable copy outside the app bundle.
    static func syncBundledExtension() {
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: installedURL)
        try? fm.createDirectory(at: installedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.copyItem(at: bundled, to: installedURL)
    }
}
