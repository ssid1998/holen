import AppKit
import MDMCore
import SwiftUI

/// The menu-bar companion: total speed in the bar, active downloads in the popover.
struct MenuBarLabel: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        let speed = manager.live.values.reduce(0) { $0 + $1.speed }
        HStack(spacing: 3) {
            Image(systemName: "arrow.down.circle")
            if speed > 1 { Text(Format.speed(speed)).monospacedDigit() }
        }
    }
}

struct MenuBarPopover: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.openWindow) private var openWindow

    private var running: [Download] {
        manager.downloads.filter { $0.status.isActive || $0.status == .queued }
    }

    var body: some View {
        let speed = manager.live.values.reduce(0) { $0 + $1.speed }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(running.isEmpty ? "Stow" : "Stow · \(running.count) active").font(.headline)
                Spacer()
                if speed > 1 { Text(Format.speed(speed)).monospacedDigit().foregroundStyle(.secondary) }
            }
            if running.isEmpty {
                Text("No active downloads").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 40)
            } else {
                ForEach(running.prefix(6)) { download in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(download.fileName).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(manager.live[download.id].map { Format.speed($0.speed) } ?? "").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        IDMProgressBar(value: download.progress ?? 0, compact: true).frame(height: 5)
                    }
                }
            }
            Divider()
            HStack {
                Button("Open MDM") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                if !running.isEmpty {
                    Button("Pause All") { manager.pauseAll() }
                } else if manager.downloads.contains(where: \.status.canStart) {
                    Button("Resume All") { manager.resumeAll() }
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 300)
    }
}
