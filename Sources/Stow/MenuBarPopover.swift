import AppKit
import MDMCore
import QuickLookThumbnailing
import StowAppSupport
import StowOrganizer
import SwiftUI

/// The menu-bar companion: total speed in the bar, active downloads in the popover.
struct MenuBarLabel: View {
    @Environment(DownloadManager.self) private var manager

    /// The Needle Down Burst mark as a template image, so macOS tints it for light, dark and highlighted menu bars.
    @MainActor private static let markImage: NSImage = {
        let renderer = ImageRenderer(content: StowMarkShape().fill(.black).frame(width: 18, height: 16).padding(1))
        renderer.scale = 4
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        return image
    }()

    var body: some View {
        let speed = manager.live.values.reduce(0) { $0 + $1.speed }
        HStack(spacing: 3) {
            Image(nsImage: Self.markImage)
            if speed > 1 { Text(Format.speed(speed)).monospacedDigit() }
        }
    }
}

struct MenuBarPopover: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @State private var recent: [RecentHardlinkEntry] = []
    @State private var gridMode = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private func fileProvider(_ item: RecentHardlinkEntry) -> NSItemProvider {
        let url = URL(fileURLWithPath: item.originalPath)
        guard let fp = try? FileFingerprint.inspect(url).fingerprint,
              fp.volumeID == item.fingerprint.volumeID, fp.inode == item.fingerprint.inode else { return NSItemProvider() }
        return NSItemProvider(object: url as NSURL)
    }

    private var running: [Download] {
        manager.downloads.filter { $0.status.isActive || $0.status == .queued }
    }

    var body: some View {
        let speed = manager.live.values.reduce(0) { $0 + $1.speed }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(running.isEmpty ? "Holen" : "Holen · \(running.count) active").font(.headline)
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
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(download.fileName) progress")
                            .accessibilityValue(download.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Receiving")
                    }
                }
            }
            if recent.isEmpty {
                Divider()
                Text("Recent Downloads").font(.headline)
                Text("Files appear here after you sort them. Drag a file to another app or restore it to its original folder.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Divider()
                HStack {
                    Text("Recent Downloads").font(.headline)
                    Spacer()
                    Button { gridMode.toggle() } label: { Image(systemName: gridMode ? "list.bullet" : "square.grid.2x2") }
                        .accessibilityLabel(gridMode ? "Show recent downloads as a list" : "Show recent downloads as a grid")
                }
                ScrollView {
                    if gridMode {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 10) {
                            ForEach(recent, id: \.linkPath) { item in
                                VStack(spacing: 3) {
                                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: item.originalPath)) } label: {
                                        RecentThumbnail(url: URL(fileURLWithPath: item.originalPath))
                                    }.buttonStyle(.plain)
                                    .accessibilityLabel(URL(fileURLWithPath: item.originalPath).lastPathComponent)
                                    .onDrag { fileProvider(item) }
                                    Text(URL(fileURLWithPath: item.originalPath).lastPathComponent).font(.caption2).lineLimit(1)
                                    Button("Restore") { Task { await organizer.restoreRecent(item, manager: manager); recent = await organizer.recentEntries() } }.font(.caption2)
                                        .accessibilityLabel("Restore \(URL(fileURLWithPath: item.originalPath).lastPathComponent) to its original folder")
                                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.originalPath)]) }.font(.caption2)
                                        .accessibilityLabel("Reveal \(URL(fileURLWithPath: item.originalPath).lastPathComponent) in Finder")
                                }
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(recent, id: \.linkPath) { item in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Button(URL(fileURLWithPath: item.originalPath).lastPathComponent) { NSWorkspace.shared.open(URL(fileURLWithPath: item.originalPath)) }.lineLimit(1)
                                            .onDrag { fileProvider(item) }
                                        Text("→ " + URL(fileURLWithPath: item.originalPath).deletingLastPathComponent().lastPathComponent).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.originalPath)]) }
                                        .accessibilityLabel("Reveal \(URL(fileURLWithPath: item.originalPath).lastPathComponent) in Finder")
                                    Button("Restore") { Task { await organizer.restoreRecent(item, manager: manager); recent = await organizer.recentEntries() } }
                                        .accessibilityLabel("Restore \(URL(fileURLWithPath: item.originalPath).lastPathComponent) to its original folder")
                                }.font(.caption)
                            }
                        }
                    }
                }.frame(maxHeight: 220)
            }
            Divider()
            HStack {
                Button("Tidy Downloads…") {
                    organizer.requestMainAction(.showTidy)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Open Holen") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                if !running.isEmpty {
                    Button("Pause All") { manager.pauseAll() }
                } else if manager.downloads.contains(where: \.status.canStart) {
                    Button("Resume All") { manager.resumeAll() }
                }
            }
            .buttonStyle(.borderless)
            Divider()
            HStack {
                Button("Settings…") {
                    NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Quit Holen", role: .destructive) {
                    NotificationCenter.default.post(name: .quitHolenFully, object: nil)
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 320)
        .task { recent = await organizer.recentEntries() }
        .onAppear { Task { recent = await organizer.recentEntries() } }
        .onChange(of: organizer.history.count) { _, _ in
            Task { recent = await organizer.recentEntries() }
        }
    }
}

private struct RecentThumbnail: View {
    let url: URL
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: "doc").font(.title2).foregroundStyle(.secondary) }
        }
        .frame(width: 56, height: 48)
        .task(id: url) {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 112, height: 96), scale: 1, representationTypes: .thumbnail)
            image = await withCheckedContinuation { continuation in
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { thumbnail, _ in continuation.resume(returning: thumbnail?.nsImage) }
            }
        }
    }
}
