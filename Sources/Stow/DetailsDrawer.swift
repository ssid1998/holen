import MDMCore
import SwiftUI

/// The selected download's segment map and numbers, under the list. Replaces a progress pop-up per download.
struct DetailsDrawer: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.colorScheme) private var scheme
    let download: Download

    var body: some View {
        let live = manager.live[download.id]
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(download.fileName + (live.map { " · \($0.connections) connections" } ?? ""))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.textPrimary(scheme))
                if download.parts.isEmpty {
                    IDMProgressBar(value: download.progress ?? 0, dimmed: download.status == .paused).frame(height: 8)
                } else {
                    ForEach(Array(download.parts.enumerated()), id: \.offset) { _, part in SegmentBar(part: part) }
                }
                Text(statusLine).foregroundStyle(download.status.isFailure ? Theme.errorText(scheme) : Theme.textSecondary(scheme)).lineLimit(2)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                row("Downloaded", Format.size(download.receivedBytes) + (download.progress.map { " (\(Int($0 * 100))%)" } ?? ""))
                row("Transfer rate", live.map { Format.speed($0.speed) } ?? "")
                row("Time left", Format.timeLeft(download, speed: live?.speed))
            }
            .frame(width: Theme.Metrics.inspectorStatsWidth, alignment: .leading)
        }
        .font(Theme.captionFont)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, maxHeight: Theme.Metrics.inspectorHeight, alignment: .leading)
        .background(Theme.bgSidebar(scheme))
    }

    private var statusLine: String {
        let resumable = download.parts.allSatisfy(\.acceptsRanges) && !download.parts.isEmpty ? "Yes" : "No"
        let sourceNote = [download.sourceApp, download.tag].compactMap { $0 }.joined(separator: " · ")
        let suffix = sourceNote.isEmpty ? "" : " · \(sourceNote)"
        switch download.status {
        case .downloading: return "Receiving data… · Resume capability: \(resumable)\(suffix)"
        case .paused: return "Stopped · Resume capability: \(resumable)\(suffix)"
        case .queued: return "Waiting in queue\(suffix)"
        case .resolving: return "Connecting…\(suffix)"
        case .merging: return "Merging video and audio…\(suffix)"
        case .completed: return "Complete" + (download.finishedAt.map { " · \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "") + suffix
        case .failed(let message): return message
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(Theme.textSecondary(scheme))
            Text(value).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(Theme.textPrimary(scheme))
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
