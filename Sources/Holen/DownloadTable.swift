import AppKit
import HolenCore
import HolenAppSupport
import SwiftUI

struct DownloadTable: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(Popups.self) private var popups
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.colorScheme) private var scheme
    let downloads: [Download]
    @Binding var selection: Set<UUID>

    var body: some View {
        Table(downloads, selection: $selection) {
            TableColumn("File Name") { download in
                HStack(spacing: 6) {
                    CategoryIcon(category: download.category, size: 13)
                    Text(download.fileName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.textPrimary(scheme))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 160, ideal: 260)
            TableColumn("Size") { download in
                Text(Format.size(download.totalBytes)).monospacedDigit().font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
            }
            .width(min: 60, ideal: 75)
            TableColumn("Status") { download in
                HStack(spacing: 6) {
                    Text(statusText(download))
                        .font(Theme.captionFont)
                        .foregroundStyle(download.status.isFailure ? Theme.errorText(scheme) : (download.status == .downloading ? Theme.textPrimary(scheme) : Theme.textSecondary(scheme)))
                        .monospacedDigit()
                        .lineLimit(1)
                    if download.status == .downloading || download.status == .paused, let progress = download.progress {
                        IDMProgressBar(value: progress, dimmed: download.status == .paused, compact: true)
                            .frame(width: 64, height: 4)
                    }
                }
                .help(statusText(download))
            }
            .width(min: 90, ideal: 140)
            TableColumn("Time left") { download in
                Text(Format.timeLeft(download, speed: manager.live[download.id]?.speed)).monospacedDigit().font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
            }
            .width(min: 55, ideal: 70)
            TableColumn("Rate") { download in
                Text(download.status == .downloading ? (manager.live[download.id].map { Format.speed($0.speed) } ?? "") : "").monospacedDigit().font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
            }
            .width(min: 70, ideal: 90)
            TableColumn("Source / Folder") { download in
                Text(sourceAndFolder(download))
                    .font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
                    .lineLimit(1).truncationMode(.middle)
            }
            .width(min: 120, ideal: 170)
        }
        .font(.system(size: 11, weight: .medium))
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: UUID.self) { ids in
            menu(for: manager.downloads.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            for download in manager.downloads where ids.contains(download.id) {
                if download.status == .completed {
                    NSWorkspace.shared.open(download.destination)
                } else {
                    if download.status.canStart { manager.resume(download.id) }
                    popups.showProgress(download.id)
                }
            }
        }
        .onDeleteCommand { organizer.deleteDownloads(selection, manager: manager); selection = [] }
        .background(CapsuleSelection(selection: selection, rowCount: downloads.count, scheme: scheme))
    }

    /// "Chrome → Invoices", like the preview; just the folder when the source app is unknown.
    private func sourceAndFolder(_ download: Download) -> String {
        let source = [download.sourceApp, download.tag].compactMap { $0 }.joined(separator: " · ")
        let folder = download.directory.lastPathComponent
        return source.isEmpty ? folder : "\(source) → \(folder)"
    }

    private func statusText(_ download: Download) -> String {
        switch download.status {
        case .completed: "Complete"
        case .queued: "Queued"
        case .resolving: "Connecting…"
        case .merging: "Merging…"
        case .failed(let message): "Error: \(message)"
        case .downloading, .paused:
            download.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? (download.status == .paused ? "Stopped" : "Receiving…")
        }
    }

    @ViewBuilder
    private func menu(for items: [Download]) -> some View {
        let ids = Set(items.map(\.id))
        if items.count == 1, let download = items.first, download.status == .completed {
            Button("Open") { NSWorkspace.shared.open(download.destination) }
        }
        if items.contains(where: { $0.status == .completed }) {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(items.filter { $0.status == .completed }.map(\.destination))
            }
        }
        if items.count == 1, let download = items.first, download.status != .completed {
            Button("Show Progress") { popups.showProgress(download.id) }
        }
        if items.contains(where: \.status.canStart) {
            Button("Resume") { items.forEach { manager.resume($0.id) } }
        }
        if items.contains(where: { $0.status.isActive || $0.status == .queued }) {
            Button("Pause") { items.forEach { manager.pause($0.id) } }
        }
        Button("Copy Address") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(items.map(\.source.displayURL.absoluteString).joined(separator: "\n"), forType: .string)
        }
        Divider()
        Button("Remove from List") { manager.remove(ids, deleteFiles: false); selection.subtract(ids) }
        if items.contains(where: { $0.status == .completed }) {
            Button("Move File to Trash", role: .destructive) { organizer.deleteDownloads(ids, manager: manager); selection.subtract(ids) }
        }
    }
}

struct CategoryIcon: View {
    let category: HolenCore.Category
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HolenIcon(glyph: HolenGlyph(category: category), size: size, lineWidth: 1.6)
            .foregroundStyle(Theme.textSecondary(scheme))
            .frame(width: size, height: size)
    }
}

enum Format {
    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    static func timeLeft(_ download: Download, speed: Double?) -> String {
        guard download.status == .downloading, let speed, speed > 1, let total = download.totalBytes else { return "" }
        let seconds = Double(total - download.receivedBytes) / speed
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? ""
    }
}


/// Draws the selected rows as capsules. The system Table only offers a rounded rectangle, so its own highlight is
/// switched off and a capsule is placed behind the selected rows instead.
private struct CapsuleSelection: NSViewRepresentable {
    let selection: Set<UUID>
    let rowCount: Int
    let scheme: ColorScheme

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        let color = NSColor(Theme.bgSelected(scheme))
        DispatchQueue.main.async { [weak view] in
            guard let view, let table = Self.table(near: view) else { return }
            context.coordinator.attach(to: table, color: color)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private static func table(near view: NSView) -> NSTableView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let table = find(in: current) { return table }
            ancestor = current.superview
        }
        return nil
    }

    private static func find(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews { if let table = find(in: child) { return table } }
        return nil
    }

    @MainActor final class Coordinator: NSObject {
        private weak var table: NSTableView?
        private var color = NSColor.selectedContentBackgroundColor
        private var pills: [NSView] = []
        private var observers: [NSObjectProtocol] = []

        func attach(to table: NSTableView, color: NSColor) {
            self.color = color
            if self.table !== table {
                observers.forEach(NotificationCenter.default.removeObserver)
                self.table = table
                let refresh: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
                observers = [
                    NotificationCenter.default.addObserver(forName: NSTableView.selectionDidChangeNotification, object: table, queue: .main, using: refresh),
                    NotificationCenter.default.addObserver(forName: NSTableView.columnDidResizeNotification, object: table, queue: .main, using: refresh),
                    NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: table, queue: .main, using: refresh)
                ]
                table.postsFrameChangedNotifications = true
            }
            table.selectionHighlightStyle = .none
            refresh()
        }

        private func refresh() {
            guard let table else { return }
            let rows = table.selectedRowIndexes
            while pills.count > rows.count { pills.removeLast().removeFromSuperview() }
            while pills.count < rows.count {
                let pill = NSView(frame: .zero)
                pill.wantsLayer = true
                table.addSubview(pill, positioned: .below, relativeTo: nil)
                pills.append(pill)
            }
            for (pill, row) in zip(pills, rows) {
                let rect = table.rect(ofRow: row).insetBy(dx: 8, dy: 1)
                pill.frame = rect
                pill.layer?.cornerRadius = rect.height / 2
                pill.layer?.backgroundColor = color.cgColor
            }
        }
    }
}
