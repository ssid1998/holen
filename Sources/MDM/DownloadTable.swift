import AppKit
import MDMCore
import SwiftUI

struct DownloadTable: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(Popups.self) private var popups
    let downloads: [Download]
    @Binding var selection: Set<UUID>

    var body: some View {
        Table(downloads, selection: $selection) {
            TableColumn("File Name") { download in
                HStack(spacing: 6) {
                    CategoryIcon(category: download.category, size: 16)
                    Text(download.fileName).lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 160, ideal: 260)
            TableColumn("Size") { download in
                Text(Format.size(download.totalBytes)).monospacedDigit()
            }
            .width(min: 60, ideal: 75)
            TableColumn("Status") { download in
                HStack(spacing: 6) {
                    if download.status == .downloading || download.status == .paused, let progress = download.progress {
                        IDMProgressBar(value: progress, dimmed: download.status == .paused, compact: true)
                            .frame(width: 64, height: 6)
                    }
                    Text(statusText(download))
                        .foregroundStyle(download.status.isFailure ? .red : .primary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .help(statusText(download))
            }
            .width(min: 90, ideal: 140)
            TableColumn("Time left") { download in
                Text(Format.timeLeft(download, speed: manager.live[download.id]?.speed)).monospacedDigit()
            }
            .width(min: 55, ideal: 70)
            TableColumn("Rate") { download in
                Text(manager.live[download.id].map { Format.speed($0.speed) } ?? "").monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn("Last Try") { download in
                Text((download.finishedAt ?? download.addedAt).formatted(.dateTime.month(.abbreviated).day().hour().minute()))
            }
            .width(min: 90, ideal: 110)
            TableColumn("Description") { download in
                Text(download.note ?? "").lineLimit(1)
            }
            .width(min: 80, ideal: 140)
        }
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
        .onDeleteCommand { manager.remove(selection, deleteFiles: false); selection = [] }
    }

    private func statusText(_ download: Download) -> String {
        switch download.status {
        case .completed: "Complete"
        case .queued: "Queued"
        case .resolving: "Connecting…"
        case .merging: "Merging…"
        case .failed(let message): "Error: \(message)"
        case .downloading, .paused:
            download.progress.map { $0.formatted(.percent.precision(.fractionLength(2))) } ?? (download.status == .paused ? "Stopped" : "Receiving…")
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
            Button("Move File to Trash", role: .destructive) { manager.remove(ids, deleteFiles: true); selection.subtract(ids) }
        }
    }
}

struct CategoryIcon: View {
    let category: MDMCore.Category
    let size: CGFloat

    private var tint: Color {
        switch category {
        case .video: .purple
        case .music: .pink
        case .documents: .blue
        case .compressed: .brown
        case .programs: .green
        case .other: .gray
        }
    }

    var body: some View {
        Image(systemName: category.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.25))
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
