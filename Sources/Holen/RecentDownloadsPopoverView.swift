import AppKit
import HolenAppSupport
import HolenCore
import HolenOrganizer
import SwiftUI

struct RecentPopoverItem: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let fileName: String
    let folderLabel: String
    let date: Date
    let exists: Bool

    /// Rejects internal Holen support paths (e.g. the legacy Dock hardlink mirror)
    /// so opening, revealing, or copying always targets the user's real file.
    static func isInternalSupportPath(_ path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        return normalized.contains("/library/application support/holen/")
            || normalized.hasSuffix("/library/application support/holen")
    }

    static func merge(
        recentEntries: [RecentHardlinkEntry],
        downloads: [Download],
        downloadsDirectory: URL,
        maxItems: Int = 30
    ) -> [RecentPopoverItem] {
        var byPath: [String: (url: URL, date: Date)] = [:]

        for entry in recentEntries {
            let path = entry.originalPath
            guard !isInternalSupportPath(path) else { continue }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let key = url.path
            if let existing = byPath[key], existing.date >= entry.addedAt {
                continue
            }
            byPath[key] = (url, entry.addedAt)
        }

        for download in downloads where download.status == .completed {
            let url = download.destination.standardizedFileURL
            guard !isInternalSupportPath(url.path) else { continue }
            let date = download.finishedAt ?? download.addedAt
            let key = url.path
            if let existing = byPath[key], existing.date >= date {
                continue
            }
            byPath[key] = (url, date)
        }

        let canonicalDownloads = downloadsDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let fm = FileManager.default

        return byPath.values
            .sorted { $0.date > $1.date }
            .prefix(maxItems)
            .map { item in
                let url = item.url
                let folderLabel = Self.folderLabel(for: url, downloadsRoot: canonicalDownloads)
                let exists = fm.fileExists(atPath: url.path)
                return RecentPopoverItem(
                    id: url.path,
                    url: url,
                    fileName: url.lastPathComponent,
                    folderLabel: folderLabel,
                    date: item.date,
                    exists: exists
                )
            }
    }

    private static func folderLabel(for url: URL, downloadsRoot: String) -> String {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        if parent == downloadsRoot {
            return "Downloads"
        }
        if parent.hasPrefix(downloadsRoot + "/") {
            let relative = String(parent.dropFirst(downloadsRoot.count + 1))
            if let first = relative.split(separator: "/").first {
                return String(first)
            }
        }
        return url.deletingLastPathComponent().lastPathComponent
    }
}

struct RecentDownloadsPopoverView: View {
    let manager: DownloadManager
    let organizer: OrganizerModel
    let downloadsDirectory: URL
    let onOpenDownloads: () -> Void
    let onOpenHolen: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue
    @State private var items: [RecentPopoverItem] = []
    @State private var selectedID: String?
    @State private var hoveredID: String?
    @State private var loadedOnce = false

    private static let popoverWidth: CGFloat = 340
    private static let maxListHeight: CGFloat = 360

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: Self.popoverWidth)
        .background(.regularMaterial)
        .task {
            await reload()
        }
        .onChange(of: manager.downloads.count) { _, _ in
            Task { await reload() }
        }
        .onKeyPress(.upArrow) {
            moveSelection(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(delta: 1)
            return .handled
        }
        .onKeyPress(.return) {
            if let selected = selectedItem {
                if NSEvent.modifierFlags.contains(.command) {
                    revealItem(selected)
                } else {
                    openItem(selected)
                }
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Recent Downloads")
                .font(Theme.headingFont(size: 13).weight(.semibold))
                .foregroundStyle(Theme.textPrimary(colorScheme))

            Spacer()

            if !items.isEmpty {
                Text(items.count == 1 ? "1 file" : "\(items.count) files")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(Theme.textMuted(colorScheme))
            }

            Menu {
                Button("Settings…") {
                    onDismiss()
                    onOpenSettings()
                }
                Button("Open Downloads") {
                    onDismiss()
                    onOpenDownloads()
                }
                Divider()
                Button("Quit Holen") {
                    onDismiss()
                    onQuit()
                }
            } label: {
                Image(systemName: Theme.Symbols.settings)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary(colorScheme))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Settings menu")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.textMuted(colorScheme))
                Text(loadedOnce ? "No recent downloads yet." : "Loading…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.textSecondary(colorScheme))
                if loadedOnce {
                    Text("New downloads and sorted files appear here automatically.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted(colorScheme))
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 32)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { item in
                        row(for: item)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: Self.maxListHeight)
        }
    }

    private func row(for item: RecentPopoverItem) -> some View {
        let isHighlighted = selectedID == item.id || hoveredID == item.id
        return HStack(spacing: 10) {
            Image(nsImage: fileIcon(for: item))
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
                .opacity(item.exists ? 1 : 0.45)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(item.exists ? Theme.textPrimary(colorScheme) : Theme.textMuted(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text(item.exists ? relativeDate(item.date) : "Moved or deleted")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted(colorScheme))

                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textMuted(colorScheme))

                    Text(item.folderLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary(colorScheme))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isHighlighted && item.exists {
                Button {
                    revealItem(item)
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary(colorScheme))
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help("Show in Downloads")
                .accessibilityLabel("Show \(item.fileName) in Finder")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHighlighted ? Theme.bgSelected(colorScheme) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
        }
        .onTapGesture {
            selectedID = item.id
            if item.exists {
                openItem(item)
            }
        }
        .contextMenu {
            if item.exists {
                Button("Open") { openItem(item) }
                Button("Show in Finder") { revealItem(item) }
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.fileName), \(item.folderLabel)")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                onDismiss()
                onOpenDownloads()
            } label: {
                Text("Open Downloads")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                onDismiss()
                onOpenHolen()
            } label: {
                Text("Open Holen")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: colorScheme))
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @MainActor
    private func reload() async {
        let recentEntries = await organizer.recent.entries()
        let downloads = manager.downloads
        let merged = RecentPopoverItem.merge(
            recentEntries: recentEntries,
            downloads: downloads,
            downloadsDirectory: downloadsDirectory
        )
        items = merged
        loadedOnce = true
        if let selectedID, !merged.contains(where: { $0.id == selectedID }) {
            self.selectedID = merged.first?.id
        } else if self.selectedID == nil {
            self.selectedID = merged.first?.id
        }
    }

    private var selectedItem: RecentPopoverItem? {
        guard let selectedID else { return items.first }
        return items.first(where: { $0.id == selectedID }) ?? items.first
    }

    private func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        guard let currentID = selectedID,
              let index = items.firstIndex(where: { $0.id == currentID }) else {
            selectedID = items.first?.id
            return
        }
        let next = max(0, min(items.count - 1, index + delta))
        selectedID = items[next].id
    }

    private func openItem(_ item: RecentPopoverItem) {
        guard item.exists, !RecentPopoverItem.isInternalSupportPath(item.url.path) else { return }
        onDismiss()
        NSWorkspace.shared.open(item.url)
    }

    private func revealItem(_ item: RecentPopoverItem) {
        guard item.exists, !RecentPopoverItem.isInternalSupportPath(item.url.path) else { return }
        onDismiss()
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    private func fileIcon(for item: RecentPopoverItem) -> NSImage {
        if item.exists {
            return NSWorkspace.shared.icon(forFile: item.url.path)
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    private func relativeDate(_ date: Date) -> String {
        let calendar = Calendar.current
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "h:mm a"
        if calendar.isDateInToday(date) {
            return "Today · \(timeFormatter.string(from: date))"
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday · \(timeFormatter.string(from: date))"
        }
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "MMM d · h:mm a"
        return dayFormatter.string(from: date)
    }
}
