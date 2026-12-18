import AppKit
import HolenCore
import HolenOrganizer
import SwiftUI
import UniformTypeIdentifiers

/// Flat transfer list for BitTorrent tasks matching Holen's calm Gist-style table layout.
struct TorrentsListView: View {
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(\.colorScheme) private var scheme
    let tasks: [TorrentTask]
    @Binding var selection: Set<UUID>
    let onAdd: () -> Void

    @State private var isDropTargeted = false
    @State private var copiedDiagnostics = false
    @State private var pendingRemoval: TorrentTask?
    @State private var showArrivalNotice = false

    private var arrivalTask: TorrentTask? {
        guard let id = torrentManager.lastOpenedTaskID else { return nil }
        return tasks.first { $0.id == id }
    }

    private static let helperMissingMessage = "Torrents need the Holen transfer helper, which is not installed in this build."

    var body: some View {
        VStack(spacing: 0) {
            columnHeader
            Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)

            if !tasks.isEmpty && !torrentManager.isHelperAvailable {
                helperUnavailableBanner
                Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
            }

            if showArrivalNotice, let arrivalTask, arrivalTask.state == .paused {
                Text("Added paused from your browser. Press Resume when you're ready.")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
            }

            if tasks.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tasks) { task in
                            torrentRow(task)
                            Rectangle()
                                .fill(Theme.borderLine(scheme).opacity(0.6))
                                .frame(height: 1)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bgPage(scheme))
        .task { await torrentManager.refreshHelperAvailability() }
        .onAppear {
            if let id = torrentManager.lastOpenedTaskID, tasks.contains(where: { $0.id == id }) {
                selection = [id]
                showArrivalNotice = arrivalTask?.state == .paused
            }
        }
        .onChange(of: torrentManager.lastOpenedTaskID) { _, newID in
            guard let newID else { return }
            selection = [newID]
            showArrivalNotice = true
        }
        .onChange(of: tasks) { _, updated in
            if showArrivalNotice {
                let current = updated.first { $0.id == torrentManager.lastOpenedTaskID }
                if current?.state != .paused { showArrivalNotice = false }
            }
        }
        .onDisappear { showArrivalNotice = false }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Theme.accent(.amber, scheme: scheme), lineWidth: 2)
                    .padding(4)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }
        .confirmationDialog(
            "Remove torrent?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { task in
            Button("Remove from List") {
                pendingRemoval = nil
                Task {
                    await torrentManager.remove(id: task.id, deleteData: false)
                    selection.remove(task.id)
                }
            }
            Button("Remove and Delete Staged Data", role: .destructive) {
                pendingRemoval = nil
                Task {
                    await torrentManager.remove(id: task.id, deleteData: true)
                    selection.remove(task.id)
                }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { task in
            Text("Choose whether to keep or delete staged files for \(task.name).")
        }
    }

    private var helperUnavailableBanner: some View {
        HStack(spacing: 8) {
            Text(Self.helperMissingMessage)
                .font(Theme.captionFont)
                .foregroundStyle(Theme.errorText(scheme))
            Spacer(minLength: 8)
            copyDiagnosticsButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Theme.bgPage(scheme))
    }

    private var copyDiagnosticsButton: some View {
        Button(copiedDiagnostics ? "Copied" : "Copy diagnostics") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(torrentManager.diagnosticsText(), forType: .string)
            copiedDiagnostics = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                copiedDiagnostics = false
            }
        }
        .buttonStyle(.plain)
        .font(Theme.captionFont)
        .foregroundStyle(Theme.textSecondary(scheme))
    }

    private var columnHeader: some View {
        HStack(spacing: 0) {
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 14)
            headerDivider
            Text("Size")
                .frame(width: 84, alignment: .trailing)
                .padding(.horizontal, 8)
            headerDivider
            Text("Status")
                .frame(width: 170, alignment: .leading)
                .padding(.horizontal, 8)
            headerDivider
            Text("Rate")
                .frame(width: 96, alignment: .trailing)
                .padding(.horizontal, 8)
            headerDivider
            Text("Peers")
                .frame(width: 74, alignment: .trailing)
                .padding(.horizontal, 8)
            headerDivider
            Text("Actions")
                .frame(width: 108, alignment: .trailing)
                .padding(.trailing, 12)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Theme.textMuted(scheme))
        .frame(height: Theme.Metrics.columnHeaderHeight)
        .background(Theme.bgPage(scheme))
    }

    private var headerDivider: some View {
        Rectangle()
            .fill(Theme.borderLine(scheme))
            .frame(width: 1, height: 14)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Theme.textMuted(scheme))
            Text("No torrents yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary(scheme))
            if torrentManager.isHelperAvailable {
                Text("Paste a magnet: link or drop a .torrent file. Active torrents stay isolated in staging until 100% verified.")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                if let error = torrentManager.lastError {
                    Text(error)
                        .font(Theme.captionFont)
                        .foregroundStyle(Theme.errorText(scheme))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
                Button("Add Magnet or .torrent…", action: onAdd)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 4)
            } else {
                Text(Self.helperMissingMessage)
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                copyDiagnosticsButton
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func torrentRow(_ task: TorrentTask) -> some View {
        let isSelected = selection.contains(task.id)
        return HStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: stateSymbol(task.state))
                    .font(.system(size: 12))
                    .foregroundStyle(task.state == .failed ? Theme.errorText(scheme) : Theme.textSecondary(scheme))
                    .frame(width: 14)
                Text(task.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14)

            Text(Format.size(task.totalBytes))
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(Theme.textSecondary(scheme))
                .frame(width: 84, alignment: .trailing)
                .padding(.horizontal, 8)

            statusCell(task)
                .frame(width: 170, alignment: .leading)
                .padding(.horizontal, 8)

            Text(rateText(task))
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(Theme.textSecondary(scheme))
                .frame(width: 96, alignment: .trailing)
                .padding(.horizontal, 8)

            Text(peersText(task))
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(Theme.textSecondary(scheme))
                .frame(width: 74, alignment: .trailing)
                .padding(.horizontal, 8)

            rowActions(task)
                .frame(width: 108, alignment: .trailing)
                .padding(.trailing, 12)
        }
        .frame(minHeight: 28)
        .padding(.vertical, 4)
        .background(isSelected ? Theme.bgSelected(scheme) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            selection = [task.id]
        }
        .contextMenu {
            if task.state == .failed {
                Button("Retry") { Task { await torrentManager.retry(id: task.id) } }
                Divider()
                Button("Remove…", role: .destructive) { pendingRemoval = task }
            } else {
                if task.state.canResume {
                    Button("Resume") { Task { await torrentManager.resume(id: task.id) } }
                }
                if task.state.canPause {
                    Button("Pause") { Task { await torrentManager.pause(id: task.id) } }
                }
                Divider()
                Button("Remove from List", role: .destructive) {
                    Task {
                        await torrentManager.remove(id: task.id, deleteData: false)
                        selection.remove(task.id)
                    }
                }
                Button("Remove and Delete Staged Data", role: .destructive) {
                    Task {
                        await torrentManager.remove(id: task.id, deleteData: true)
                        selection.remove(task.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusCell(_ task: TorrentTask) -> some View {
        switch task.state {
        case .paused:
            let pct = Int((task.pieceProgress.overallFraction * 100).rounded())
            HStack(spacing: 6) {
                Text("Paused \(pct)%")
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .frame(width: 58, alignment: .leading)
                    .lineLimit(1)
                IDMProgressBar(value: task.pieceProgress.overallFraction, dimmed: true, compact: true)
                    .frame(height: 4)
            }
        case .downloading:
            let pct = Int((task.pieceProgress.overallFraction * 100).rounded())
            HStack(spacing: 6) {
                Text("\(pct)%")
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(Theme.textSecondary(scheme))
                    .frame(width: 32, alignment: .trailing)
                IDMProgressBar(
                    value: task.pieceProgress.overallFraction,
                    dimmed: false,
                    compact: true
                )
                .frame(height: 4)
            }
        case .queued:
            Text("Queued")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary(scheme))
        case .fetchingMetadata, .verifying:
            Text("Checking")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary(scheme))
        case .seeding:
            Text("Seeding")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textPrimary(scheme))
        case .completed:
            Text(torrentManager.handedOffTaskIDs.contains(task.id) ? "Completed · Handed off" : "Completed")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary(scheme))
                .lineLimit(1)
        case .failed:
            let reason = (task.resolvedFailureReason ?? .checkingFailed).displayText
            Text(reason)
                .font(.system(size: 11))
                .foregroundStyle(Theme.errorText(scheme))
                .lineLimit(1)
                .help(task.errorMessage ?? reason)
        }
    }

    private func rowActions(_ task: TorrentTask) -> some View {
        HStack(spacing: 8) {
            if task.state == .failed {
                Button("Retry") {
                    Task { await torrentManager.retry(id: task.id) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textPrimary(scheme))
                .help("Retry")
                .accessibilityLabel("Retry \(task.name)")

                Button("Remove…") {
                    pendingRemoval = task
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary(scheme))
                .help("Remove")
                .accessibilityLabel("Remove \(task.name)")
            } else {
                if task.state.canResume {
                    Button {
                        Task { await torrentManager.resume(id: task.id) }
                    } label: {
                        Image(systemName: "play.fill").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help("Resume")
                    .accessibilityLabel("Resume \(task.name)")
                } else if task.state.canPause {
                    Button {
                        Task { await torrentManager.pause(id: task.id) }
                    } label: {
                        Image(systemName: "pause.fill").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help("Pause")
                    .accessibilityLabel("Pause \(task.name)")
                }

                Button {
                    Task {
                        await torrentManager.remove(id: task.id, deleteData: false)
                        selection.remove(task.id)
                    }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary(scheme))
                .help("Remove")
                .accessibilityLabel("Remove \(task.name)")
            }
        }
    }

    private func stateSymbol(_ state: TorrentState) -> String {
        switch state {
        case .queued: "clock"
        case .fetchingMetadata, .verifying: "checkmark.shield"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .paused: "pause.circle"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func rateText(_ task: TorrentTask) -> String {
        switch task.state {
        case .downloading:
            task.downloadBytesPerSecond > 0 ? Format.speed(Double(task.downloadBytesPerSecond)) : ""
        case .seeding:
            task.uploadBytesPerSecond > 0 ? "↑ \(Format.speed(Double(task.uploadBytesPerSecond)))" : ""
        case .completed, .paused, .queued, .fetchingMetadata, .verifying, .failed:
            ""
        }
    }

    private func peersText(_ task: TorrentTask) -> String {
        guard task.state.isActive else { return "" }
        return "\(task.connectedPeers) / \(task.connectedSeeds)"
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.pathExtension.lowercased() == "torrent" else {
                    return
                }
                Task { @MainActor in
                    _ = try? await torrentManager.addTorrentFile(url)
                }
            }
        }
        return accepted
    }
}

/// 8-segment piece-range progress bar matching `DetailsDrawer` / `UI_UX_SPEC.md`.
struct TorrentSegmentBar: View {
    let progress: TorrentPieceProgress
    var dimmed: Bool = false
    @Environment(\.colorScheme) private var scheme
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue

    var body: some View {
        let bins = progress.inspectorSegments(count: 8)
        let accent = dimmed
            ? Theme.textMuted(scheme)
            : Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme)

        HStack(spacing: 2) {
            ForEach(bins, id: \.index) { bin in
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Theme.progressTrack(scheme))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(accent)
                            .frame(width: geo.size.width * min(1, max(0, bin.fraction)))
                    }
                }
            }
        }
        .frame(height: 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Torrent piece progress")
        .accessibilityValue("\(Int((progress.overallFraction * 100).rounded())) percent, \(progress.verifiedPieces) of \(progress.totalPieces) pieces verified")
    }
}

/// Bottom inspector drawer for a selected torrent, mapping piece ranges into the 8-segment bar.
struct TorrentDetailsDrawer: View {
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(\.colorScheme) private var scheme
    let task: TorrentTask

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headerTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Theme.textPrimary(scheme))
                TorrentSegmentBar(progress: task.pieceProgress, dimmed: task.state == .paused)
                Text(statusLine)
                    .foregroundStyle(task.state == .failed ? Theme.errorText(scheme) : Theme.textSecondary(scheme))
                    .lineLimit(2)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                row("Downloaded", Format.size(task.downloadedBytes) + " (\(Int((task.pieceProgress.overallFraction * 100).rounded()))%)")
                row("Transfer rate", transferRateLabel)
                row("Peers / Seeds", "\(task.connectedPeers) / \(task.connectedSeeds)")
            }
            .frame(width: Theme.Metrics.inspectorStatsWidth, alignment: .leading)
        }
        .font(Theme.captionFont)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, maxHeight: Theme.Metrics.inspectorHeight, alignment: .leading)
        .background(Theme.bgSidebar(scheme))
    }

    private var headerTitle: String {
        if task.pieceProgress.totalPieces > 0 {
            return "\(task.name) · \(task.pieceProgress.verifiedPieces)/\(task.pieceProgress.totalPieces) pieces"
        }
        return task.name
    }

    private var transferRateLabel: String {
        if task.downloadBytesPerSecond > 0 {
            return "↓ \(Format.speed(Double(task.downloadBytesPerSecond)))"
        }
        if task.uploadBytesPerSecond > 0 {
            return "↑ \(Format.speed(Double(task.uploadBytesPerSecond)))"
        }
        return ""
    }

    private var statusLine: String {
        switch task.state {
        case .queued:
            return "Queued · Staging isolated until 100% verified"
        case .fetchingMetadata:
            return "Checking metadata…"
        case .downloading:
            return "Downloading into isolated staging · \(task.stagingDirectory.lastPathComponent)"
        case .verifying:
            return "Verifying pieces…"
        case .seeding:
            let handedOff = torrentManager.handedOffTaskIDs.contains(task.id) ? " · Handed off to \(task.destinationDirectory.lastPathComponent)" : ""
            return "Seeding\(handedOff)"
        case .paused:
            return "Paused · Incomplete payload stays in staging"
        case .completed:
            let handedOff = torrentManager.handedOffTaskIDs.contains(task.id) ? " · Handed off to \(task.destinationDirectory.lastPathComponent)" : ""
            return "Complete\(handedOff)"
        case .failed:
            let reason = (task.resolvedFailureReason ?? .checkingFailed).displayText
            if let message = task.errorMessage, !message.isEmpty,
               message.caseInsensitiveCompare(reason) != .orderedSame {
                return "\(reason) · \(message)"
            }
            return reason
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(Theme.textSecondary(scheme))
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
