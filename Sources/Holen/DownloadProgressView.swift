import AppKit
import HolenCore
import HolenOrganizer
import SwiftUI

/// IDM's per-download window: status, speed limiter, and completion options, with the green bar
/// and a "Show details" pane listing every connection's segment.
struct DownloadProgressView: View {
    @Environment(DownloadManager.self) private var manager
    let id: UUID
    let setTitle: (String) -> Void
    let close: () -> Void
    @State private var showDetails = false

    private var download: Download? { manager.downloads.first { $0.id == id } }

    var body: some View {
        Group {
            if let download {
                content(download)
            } else {
                Text("This download was removed.").padding(40)
            }
        }
        .frame(width: 520)
    }

    private func content(_ download: Download) -> some View {
        let live = manager.live[download.id]
        return VStack(alignment: .leading, spacing: 12) {
            TabView {
                StatusTab(download: download, live: live).tabItem { Text("Download status") }
                SpeedLimiterTab(download: download).tabItem { Text("Speed Limiter") }
                CompletionTab().tabItem { Text("Options on completion") }
            }
            .frame(height: 230)

            IDMProgressBar(value: download.progress ?? 0)
                .frame(height: 18)

            HStack {
                Button(showDetails ? "<< Hide details" : "Show details >>") { showDetails.toggle() }
                Spacer()
                if download.status.canStart {
                    Button("Resume") { manager.resume(download.id) }.frame(minWidth: 80)
                } else {
                    Button("Pause") { manager.pause(download.id) }.frame(minWidth: 80)
                        .disabled(download.status == .merging || download.status == .completed)
                }
                Button("Cancel") {
                    if download.status != .completed { manager.pause(download.id) }
                    close()
                }
                .frame(minWidth: 80)
            }

            if showDetails { ConnectionsTable(download: download) }
        }
        .padding(16)
        .onChange(of: titleText(download), initial: true) { _, title in setTitle(title) }
    }

    private func titleText(_ download: Download) -> String {
        let percent = download.progress.map { "\(Int($0 * 100))% " } ?? ""
        return percent + download.fileName
    }
}

private struct StatusTab: View {
    let download: Download
    let live: DownloadManager.Live?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(download.source.displayURL.absoluteString)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .padding(.bottom, 4)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                row("Status", statusText, color: .blue)
                row("File size", Format.size(download.totalBytes))
                row("Downloaded", downloadedText)
                row("Transfer rate", live.map { Format.speed($0.speed) } ?? "")
                row("Time left", Format.timeLeft(download, speed: live?.speed))
                row("Resume capability", resumable)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var statusText: String {
        switch download.status {
        case .queued: "Waiting in queue…"
        case .resolving: "Connecting…"
        case .downloading: "Receiving data…"
        case .paused: "Paused"
        case .merging: "Merging video and audio…"
        case .completed: "Complete"
        case .failed(let message): message
        }
    }

    private var downloadedText: String {
        let percent = download.progress.map { " (\($0.formatted(.percent.precision(.fractionLength(2)))))" } ?? ""
        return Format.size(download.receivedBytes) + percent
    }

    private var resumable: String {
        if case .media(_, let optionID) = download.source, optionID.hasPrefix(MediaCatalog.streamPrefix) { return "Yes" }
        guard !download.parts.isEmpty, download.parts.allSatisfy({ !$0.segments.isEmpty }) else { return "Unknown" }
        return download.parts.allSatisfy(\.acceptsRanges) ? "Yes" : "No"
    }

    private func row(_ label: String, _ value: String, color: Color = .primary) -> some View {
        GridRow {
            Text(label)
            Text(value).foregroundStyle(color).monospacedDigit().lineLimit(2)
        }
    }
}

private struct SpeedLimiterTab: View {
    @Environment(DownloadManager.self) private var manager
    let download: Download
    @State private var kilobytes = 500

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Use speed limiter", isOn: Binding(
                get: { download.speedLimit != nil },
                set: { manager.setSpeedLimit(download.id, bytesPerSecond: $0 ? Int64(kilobytes) * 1024 : nil) }
            ))
            .toggleStyle(.checkbox)
            HStack {
                Text("Maximum download speed")
                TextField("", value: $kilobytes, format: .number).frame(width: 80).textFieldStyle(.roundedBorder)
                    .onSubmit(apply)
                Text("KBytes/sec")
            }
            .disabled(download.speedLimit == nil)
            Text("The limit applies to this download across all of its connections.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
        .onAppear { if let limit = download.speedLimit { kilobytes = Int(limit / 1024) } }
        .onChange(of: kilobytes) { apply() }
    }

    private func apply() {
        guard download.speedLimit != nil, kilobytes > 0 else { return }
        manager.setSpeedLimit(download.id, bytesPerSecond: Int64(kilobytes) * 1024)
    }
}

private struct CompletionTab: View {
    @AppStorage(Popups.showCompleteKey) private var showComplete = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Show download complete dialog", isOn: $showComplete).toggleStyle(.checkbox)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
    }
}

/// Progress track shared by the transfer list and inspector.
struct IDMProgressBar: View {
    let value: Double
    var dimmed = false
    var compact = false
    var cornerRadius: CGFloat? = nil
    @Environment(\.colorScheme) private var scheme
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.progressTrack(scheme))
                Rectangle()
                    .fill(dimmed ? Theme.textMuted(scheme) : Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme))
                    .frame(width: geometry.size.width * min(1, max(0, value)))
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius ?? (compact ? 2 : 3)))
        }
        .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
    }
}

/// "Show details": the segment map and one row per connection's segment.
private struct ConnectionsTable: View {
    let download: Download

    private struct Row: Identifiable {
        let id: Int
        let segment: Segment
        let part: Int
    }

    private var rows: [Row] {
        var rows: [Row] = []
        for (p, part) in download.parts.enumerated() {
            for segment in part.segments { rows.append(Row(id: rows.count + 1, segment: segment, part: p)) }
        }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(download.parts.enumerated()), id: \.offset) { index, part in
                if download.parts.count > 1 { Text(index == 0 ? "Video" : "Audio").font(.caption).foregroundStyle(.secondary) }
                SegmentBar(part: part)
            }
            Table(rows) {
                TableColumn("N.") { Text("\($0.id)").monospacedDigit() }.width(30)
                TableColumn("Downloaded") { Text(Format.size($0.segment.received)).monospacedDigit() }.width(100)
                TableColumn("Info") { row in
                    Text(row.segment.isDone ? "Complete" : (download.status == .downloading ? "Receiving data…" : "Stopped"))
                }
            }
            .frame(height: 150)
        }
    }
}

/// IDM's signature view: one bar per file, each connection's segment filling in from its own start offset.
struct SegmentBar: View {
    let part: Part
    @Environment(\.colorScheme) private var scheme
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue

    var body: some View {
        Canvas { context, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3)
            context.fill(track, with: .color(Theme.progressTrack(scheme)))
            guard let total = part.totalBytes, total > 0 else { return }
            let scale = size.width / CGFloat(total)
            context.clip(to: track)
            for segment in part.segments {
                let rect = CGRect(x: CGFloat(segment.start) * scale, y: 0, width: CGFloat(segment.received) * scale, height: size.height)
                context.fill(Path(rect), with: .color(Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme)))
                if segment.start > 0 {
                    context.fill(Path(CGRect(x: CGFloat(segment.start) * scale, y: 0, width: 1, height: size.height)),
                                 with: .color(.primary.opacity(0.35)))
                }
            }
        }
        .frame(height: 8)
    }
}

/// Eight fixed visual bins over the actual byte ranges. Multiple media parts are
/// concatenated by size, so the strip never invents eight network connections.
struct InspectorSegmentBar: View {
    let parts: [Part]
    let progress: Double?
    @Environment(\.colorScheme) private var scheme
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue

    var body: some View {
        Canvas { context, size in
            let shape = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4)
            context.clip(to: shape)
            context.fill(shape, with: .color(Theme.progressTrack(scheme)))
            let lengths = parts.compactMap(\.totalBytes)
            guard lengths.count == parts.count, lengths.allSatisfy({ $0 > 0 }) else { return }
            let total = lengths.reduce(0.0) { $0 + Double($1) }
            guard total > 0, size.width > 14 else { return }
            let width = (size.width - 14) / 8
            let color = Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme)
            var offset = 0.0
            for part in parts {
                guard let length = part.totalBytes else { continue }
                for segment in part.segments {
                    let start = min(Double(length), max(0, Double(segment.start)))
                    let end = min(Double(length), max(start, start + Double(segment.received)))
                    let lower = (offset + start) / total
                    let upper = (offset + end) / total
                    for bin in 0..<8 {
                        let left = Double(bin) / 8, right = Double(bin + 1) / 8
                        let a = max(lower, left), b = min(upper, right)
                        guard b > a else { continue }
                        let x = CGFloat(bin) * (width + 2) + CGFloat((a - left) * 8) * width
                        context.fill(Path(CGRect(x: x, y: 0, width: CGFloat((b - a) * 8) * width, height: size.height)), with: .color(color))
                    }
                }
                offset += Double(length)
            }
        }
        .frame(height: 8)
    }
}
