import HolenCore
import SwiftUI

/// The selected download's progress, aligned with the sidebar footer.
struct DetailsDrawer: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.colorScheme) private var scheme
    let download: Download

    var body: some View {
        let live = manager.live[download.id]
        let filename = download.fileName + ((download.status.isActive ? live : nil).map { " · \($0.connections) connections" } ?? "")
        let rate = download.status == .downloading && (live?.speed ?? 0) > 1 ? live.map { Format.speed($0.speed) } ?? "--" : "--"
        let remaining = Format.timeLeft(download, speed: live?.speed)
        let time = remaining.isEmpty ? "--" : remaining
        let downloaded = Format.size(download.receivedBytes) + (download.progress.map { " (\(Int($0 * 100))%)" } ?? "")
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(filename)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("File: \(filename)")
                Text(statusLine)
                    .font(.system(size: 11))
                    .foregroundStyle(download.status.isFailure ? Theme.errorText(scheme) : Theme.textSecondary(scheme))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityLabel(statusLine)
            }
            Spacer(minLength: 3)
            Group {
                if download.parts.isEmpty {
                    IDMProgressBar(value: download.progress ?? 0, dimmed: download.status == .paused, cornerRadius: 4)
                } else {
                    InspectorSegmentBar(parts: download.parts, progress: download.progress)
                }
            }
            .frame(height: 8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Download progress")
            .accessibilityValue(download.progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Unknown")
            Spacer(minLength: 3)
            (Text("Downloaded: ").foregroundColor(Theme.textSecondary(scheme)) + Text(downloaded).foregroundColor(Theme.textPrimary(scheme)) +
             Text("  |  Transfer rate: ").foregroundColor(Theme.textSecondary(scheme)) + Text(rate).foregroundColor(Theme.textPrimary(scheme)) +
             Text("  |  Time left: ").foregroundColor(Theme.textSecondary(scheme)) + Text(time).foregroundColor(Theme.textPrimary(scheme)))
                .font(.system(size: 11)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityLabel("Downloaded: \(downloaded), transfer rate: \(rate), time left: \(time)")
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, maxHeight: Theme.Metrics.inspectorHeight)
        .background(Theme.bgSidebar(scheme))
    }

    private var statusLine: String {
        let resumable = download.parts.allSatisfy(\.acceptsRanges) && !download.parts.isEmpty ? "Yes" : "No"
        let status: String
        switch download.status {
        case .downloading: status = "Receiving data…"
        case .paused: status = "Stopped"
        case .queued: status = "Waiting in queue"
        case .resolving: status = "Connecting…"
        case .merging: status = "Merging video and audio…"
        case .completed: status = "Complete"
        case .failed(let message): status = "Failed: \(message)"
        }
        let note = [download.sourceApp, download.tag].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return status + (note.isEmpty ? "" : " · \(note)") + " | Resume capability: \(resumable)"
    }
}
