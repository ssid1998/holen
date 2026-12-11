import MDMCore
import SwiftUI

/// The selected download's segment map and numbers, under the list. Replaces a progress pop-up per download.
struct DetailsDrawer: View {
    @Environment(DownloadManager.self) private var manager
    let download: Download

    var body: some View {
        let live = manager.live[download.id]
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(download.fileName + (live.map { " · \($0.connections) connections" } ?? ""))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                if download.parts.isEmpty {
                    IDMProgressBar(value: download.progress ?? 0, dimmed: download.status == .paused).frame(height: 14)
                } else {
                    ForEach(Array(download.parts.enumerated()), id: \.offset) { _, part in SegmentBar(part: part) }
                }
                Text(statusLine).foregroundStyle(download.status.isFailure ? .red : .secondary).lineLimit(2)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row("Downloaded", Format.size(download.receivedBytes) + (download.progress.map { " (\(Int($0 * 100))%)" } ?? ""))
                row("Transfer rate", live.map { Format.speed($0.speed) } ?? "")
                row("Time left", Format.timeLeft(download, speed: live?.speed))
                row("Saved to", (download.directory.path as NSString).abbreviatingWithTildeInPath)
            }
            .frame(width: 230, alignment: .leading)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var statusLine: String {
        let resumable = download.parts.allSatisfy(\.acceptsRanges) && !download.parts.isEmpty ? "Yes" : "No"
        switch download.status {
        case .downloading: return "Receiving data… · Resume capability: \(resumable)"
        case .paused: return "Stopped · Resume capability: \(resumable)"
        case .queued: return "Waiting in queue"
        case .resolving: return "Connecting…"
        case .merging: return "Merging video and audio…"
        case .completed: return "Complete" + (download.finishedAt.map { " · \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
        case .failed(let message): return message
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit().lineLimit(1).truncationMode(.middle)
        }
    }
}
