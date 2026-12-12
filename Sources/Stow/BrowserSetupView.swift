import AppKit
import MDMCore
import SwiftUI

struct BrowserSetupView: View {
    let authStore: BridgeAuthStore
    @State private var pairingCode = ""
    @State private var connected = false

    private var extensionInstalled: Bool {
        FileManager.default.fileExists(atPath: ExtensionInstaller.installedURL.appendingPathComponent("manifest.json").path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("1. Open chrome://extensions (or your browser’s extensions page) and turn on Developer mode.")
            Text("2. Select Load unpacked and choose the extension folder below.")
            if extensionInstalled {
                HStack {
                    Button("Show Extension Folder") { NSWorkspace.shared.activateFileViewerSelecting([ExtensionInstaller.installedURL]) }
                    Button("Copy Path") { copy(ExtensionInstaller.installedURL.path) }
                }
            } else {
                Text("This build has no installed browser extension. Use the packaged Holen app to install it.")
                    .foregroundStyle(.secondary)
            }
            Text("Open the Holen extension and enter this one-time code to pair.")
                .foregroundStyle(.secondary)
            HStack {
                Text("Pairing code")
                Text(pairingCode).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button("Copy Code") { copy(pairingCode) }.disabled(pairingCode.isEmpty)
                Button("New Code") { pairingCode = authStore.rotatePairingCode() }
            }
            Label(connected ? "Connected" : "Open the Holen extension to check the connection",
                  systemImage: connected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(connected ? Color.green : Color.secondary)
        }
        .font(.callout)
        .task {
            while !Task.isCancelled {
                pairingCode = authStore.currentPairingCode()
                connected = authStore.hasRecentExtensionPing
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
