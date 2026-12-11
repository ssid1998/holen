import AppKit
import MDMCore
import SwiftUI

struct SettingsView: View {
    @Environment(DownloadManager.self) private var manager
    @AppStorage(Popups.askBeforeDownloadKey) private var askBeforeDownload = true
    @AppStorage(Popups.showProgressKey) private var showProgress = false
    @AppStorage(Popups.showCompleteKey) private var showComplete = true
    @AppStorage(SecureDNSProxy.enabledKey) private var useSecureDNS = false
    @AppStorage(MediaResolver.enabledKey) private var mediaDownloadsEnabled = false
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceMode = AppearanceMode.system.rawValue

    var body: some View {
        @Bindable var manager = manager
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
            }
            Section("Downloads") {
                LabeledContent("Save to") {
                    HStack {
                        Text(manager.downloadDirectory.path).lineLimit(1).truncationMode(.middle)
                        Button("Choose…", action: chooseFolder)
                    }
                }
                Stepper("Connections per download: \(manager.connectionsPerDownload)", value: $manager.connectionsPerDownload, in: 1...16)
                Stepper("Simultaneous downloads: \(manager.maxActiveDownloads)", value: $manager.maxActiveDownloads, in: 1...8)
            }
            Section("Media") {
                Toggle("Enable video/audio downloads (yt-dlp)", isOn: $mediaDownloadsEnabled)
                Text("Off by default to keep Stow lightweight on launch. Turn on to fetch and verify yt-dlp for video pages.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Network") {
                Toggle("Use secure DNS (Cloudflare 1.1.1.1)", isOn: $useSecureDNS)
                Text("Off by default so Stow uses your system DNS. Turn on to route lookups through encrypted Cloudflare DNS.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Pop-ups") {
                Toggle("Show Download File Info before downloading", isOn: $askBeforeDownload)
                Toggle("Show the progress window when a download starts", isOn: $showProgress)
                Toggle("Show the Download complete dialog", isOn: $showComplete)
            }
            Section {
                LabeledContent("Stow version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            }
            Section("Browser extension") {
                Text("Adds a Download button to videos and sends browser downloads to Stow. Works in Chrome, Arc, Brave, Dia, and other Chromium browsers.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("1. Open chrome://extensions and turn on Developer mode.\n2. Click Load unpacked and choose the folder below.")
                    .font(.callout)
                HStack {
                    Button("Show Extension Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([ExtensionInstaller.installedURL])
                    }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ExtensionInstaller.installedURL.path, forType: .string)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 680)
        .onChange(of: useSecureDNS) { _, enabled in
            if enabled { try? SecureDNSProxy.shared.ensureStarted() }
        }
        .onChange(of: mediaDownloadsEnabled) { _, enabled in
            if enabled {
                let media = manager.media
                Task.detached(priority: .utility) { await media.prepare() }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = manager.downloadDirectory
        if panel.runModal() == .OK, let url = panel.url { manager.downloadDirectory = url }
    }
}
