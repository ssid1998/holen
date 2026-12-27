import HolenCore
import HolenAppSupport
import HolenOrganizer
import SwiftUI

/// IDM's category tree: All Downloads with one child per file type, then Unfinished and Finished.
enum SidebarItem: Hashable {
    case all, unfinished, torrents, finished, media, rules, undo
    case category(HolenCore.Category)
    case folder(URL)

    func includes(_ download: Download) -> Bool {
        switch self {
        case .all: return true
        case .unfinished: return download.status != .completed
        case .torrents: return false
        case .finished: return download.status == .completed
        case .media:
            if case .media = download.source { return true }
            return download.category == .video || download.category == .music
        case .category(let category): return download.category == category
        case .folder(let folder):
            let target = folder.standardizedFileURL.resolvingSymlinksInPath()
            let dlDir = download.directory.standardizedFileURL.resolvingSymlinksInPath()
            let dlPath = download.destination.standardizedFileURL.resolvingSymlinksInPath()
            if dlDir == target || dlPath.path.hasPrefix(target.path + "/") {
                return true
            }
            if let root = Optional(folder.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()),
               dlDir == root,
               let category = SidebarFolders.category(forFolderName: folder.lastPathComponent),
               download.category == category {
                return true
            }
            return false
        case .rules, .undo: return false
        }
    }

    var title: String {
        switch self {
        case .all: "All Downloads"
        case .unfinished: "Active"
        case .torrents: "Torrents"
        case .finished: "Completed"
        case .media: "Media"
        case .category(let category): category.title
        case .folder(let folder): folder.lastPathComponent
        case .rules: "Rules"
        case .undo: "Undo Log"
        }
    }

    var glyph: HolenGlyph {
        switch self {
        case .all: return .allDownloads
        case .unfinished: return .active
        case .torrents: return .torrents
        case .finished: return .completed
        case .media: return .media
        case .category(let category): return HolenGlyph(category: category)
        case .folder(let folder):
            let lower = folder.lastPathComponent.lowercased()
            if lower == "screenshots" { return .images }
            if let category = SidebarFolders.category(forFolderName: folder.lastPathComponent) {
                return HolenGlyph(category: category)
            }
            return .folder
        case .rules: return .rules
        case .undo: return .undoLog
        }
    }
}

struct MainView: View {
    let authStore: BridgeAuthStore
    @Environment(DownloadManager.self) private var manager
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(Popups.self) private var popups
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.openSettings) private var openSettings
    @State private var sidebar: SidebarItem = .all
    @State private var confirmedFolders: [String] = []
    @State private var folderCounts: [String: Int] = [:]
    @State private var selection: Set<UUID> = []
    @State private var torrentSelection: Set<UUID> = []
    @State private var showingAdd = false
    @State private var showingTidy = false
    @AppStorage("skippedSortingSetup") private var skipped = false
    @State private var welcomeOverride: Bool?
    @AppStorage(OrganizerModel.onboardingKey) private var onboardingComplete = false
    @State private var allExpanded = true
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false
    @State private var search = ""
    @Environment(\.colorScheme) private var scheme
    @AppStorage(MediaResolver.enabledKey) private var mediaEnabled = false
    @AppStorage(HolenAccentOption.defaultsKey) private var accentOption = HolenAccentOption.amber.rawValue

    private var visible: [Download] {
        manager.downloads.filter { sidebar.includes($0) && (search.isEmpty || $0.fileName.localizedCaseInsensitiveContains(search)) }
    }
    /// The selected download, or with nothing selected the first one running, so the drawer is rarely empty.
    private var drawerDownload: Download? {
        if selected.count == 1 { return selected[0] }
        return selection.isEmpty ? manager.downloads.first { $0.status.isActive } : nil
    }
    private var selected: [Download] { manager.downloads.filter { selection.contains($0.id) } }
    private var visibleTorrents: [TorrentTask] {
        torrentManager.tasks.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }
    private var selectedTorrents: [TorrentTask] {
        torrentManager.tasks.filter { torrentSelection.contains($0.id) }
    }
    private var drawerTorrent: TorrentTask? {
        if selectedTorrents.count == 1 { return selectedTorrents[0] }
        return torrentSelection.isEmpty ? torrentManager.tasks.first(where: \.state.isActive) : nil
    }

    private var welcomeShowing: Bool { welcomeOverride ?? (!onboardingComplete && !skipped) }

    /// Deterministic pending-action consumption (replaces 0.3s timed
    /// notifications): Settings set
    /// `organizer.pendingMainAction` before opening the main window, and
    /// MainView consumes it on appear and whenever it changes. A Tidy
    /// request made while onboarding is showing stays pending until
    /// onboarding finishes, instead of being lost or bypassing setup.
    private func consumePendingMainAction() {
        guard let action = organizer.pendingMainAction else { return }
        if action != .showOnboarding && welcomeShowing { return }
        _ = organizer.consumePendingMainAction()
        switch action {
        case .showTidy: showingTidy = true
        case .showOnboarding: welcomeOverride = true
        case .showTorrents: sidebar = .torrents
        case .selectDownloads(let paths):
            sidebar = .all
            let ids = OrganizerModel.matchingDownloadIDs(paths: paths, in: manager.downloads)
            if !ids.isEmpty { selection = ids }
        }
    }

    var body: some View {
        Group {
        if welcomeOverride ?? (!onboardingComplete && !skipped) {
            OnboardingView(authStore: authStore) { tidy in
                welcomeOverride = false
                showingTidy = tidy
                consumePendingMainAction()
            }
        } else {
            workspace
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if Trial.enabled {
                        HStack {
                            Text("Trial").bold()
                            Text("Temporary files only. Each launch starts fresh.").foregroundStyle(.secondary)
                            Spacer()
                            Button("Show Files") { NSWorkspace.shared.open(manager.downloadDirectory) }
                            Button("Tidy Downloads…") { NotificationCenter.default.post(name: .showTidy, object: nil) }
                        }.padding(12).background(.bar)
                    }
                }
                .onAppear { refreshFolders() }
                .onReceive(NotificationCenter.default.publisher(for: .showOnboarding)) { _ in
                    welcomeOverride = true
                }
        }
        }
        .background(WindowModeSizer(onboarding: welcomeOverride ?? (!onboardingComplete && !skipped)))
        // Root level (not workspace-only): the menu-bar Settings item must
        // work during onboarding too.
        .onReceive(NotificationCenter.default.publisher(for: .showSettings)) { _ in openSettings() }
        .onAppear { consumePendingMainAction() }
        .onChange(of: organizer.pendingMainAction) { _, _ in consumePendingMainAction() }
        .onChange(of: onboardingComplete) { _, _ in consumePendingMainAction() }
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            if !sidebarCollapsed {
                categories.frame(width: Theme.Metrics.sidebarWidth)
                Rectangle().fill(Theme.borderLine(scheme)).frame(width: 1)
            }
            VStack(spacing: 0) {
                toolbar
                Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
                if let notice = organizer.autoSortedNotice {
                    HStack(spacing: 8) {
                        Text("Sorted \(notice.fileName) \u{2192} \(notice.folderName)")
                            .font(Theme.captionFont)
                            .foregroundStyle(Theme.textSecondary(scheme))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button("Undo") { Task { await organizer.undoAutoSortedNotice(manager: manager) } }
                            .buttonStyle(.plain).font(Theme.captionFont)
                        Button { organizer.dismissAutoSortedNotice() } label: {
                            Image(systemName: "xmark")
                        }.buttonStyle(.plain).font(Theme.captionFont)
                        .accessibilityLabel("Dismiss")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
                }
                if sidebar == .rules { OrganizerRulesView() }
                else if sidebar == .undo { OrganizerHistoryView() }
                else if sidebar == .torrents {
                    TorrentsListView(tasks: visibleTorrents, selection: $torrentSelection) {
                        showingAdd = true
                    }
                    Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
                    if let task = drawerTorrent {
                        TorrentDetailsDrawer(task: task)
                    } else {
                        Text("Select a torrent to see piece progress.")
                            .font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
                            .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, alignment: .leading)
                            .padding(.horizontal, 14)
                            .background(Theme.bgSidebar(scheme))
                    }
                }
                else {
                    if visible.isEmpty {
                        emptyTransfers
                    } else {
                        DownloadTable(downloads: visible, selection: $selection)
                    }
                    if !visible.isEmpty || drawerDownload != nil { Divider() }
                    if let download = drawerDownload {
                        DetailsDrawer(download: download)
                    } else if !visible.isEmpty {
                        Text("Select a download to see details.")
                            .font(Theme.captionFont).foregroundStyle(Theme.textSecondary(scheme))
                            .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, alignment: .leading)
                            .padding(.horizontal, 14)
                            .background(Theme.bgSidebar(scheme))
                    }
                }
            }
            .frame(minWidth: 500)
        }
        .frame(minWidth: Theme.Metrics.minWindowWidth, minHeight: Theme.Metrics.minWindowHeight)
        // One fixed spot beside the traffic lights, so the toggle never jumps when the sidebar collapses.
        .overlay(alignment: .topLeading) { sidebarToggle }
        .background(TrafficLightAligner(centreY: Theme.Metrics.toolbarHeight / 2, leading: 14))
        .ignoresSafeArea(.container, edges: .top)
        .animation(.easeInOut(duration: 0.18), value: sidebarCollapsed)
        .background(Theme.bgPage(scheme))
        .tint(Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme))
        .onChange(of: showingTidy) { _, visible in if !visible { refreshFolders() } }
        .sheet(isPresented: $showingAdd) { AddURLSheet(onTorrentAdded: { sidebar = .torrents }) }
        .sheet(isPresented: $showingTidy) { TidyPreviewSheet() }
        .onReceive(NotificationCenter.default.publisher(for: .showTidy)) { _ in showingTidy = true }
        .alert("Holen", isPresented: Binding(get: { organizer.message != nil }, set: { if !$0 { organizer.dismissMessage() } })) {
            Button("OK") { organizer.message = nil }
            if !organizer.historyRecovered {
                Button("Show History Files") { NSWorkspace.shared.activateFileViewerSelecting([organizer.journal.fileURL]) }
                Button("Retry Recovery") { Task { await organizer.recoverAndStart(manager: manager) } }
                if !organizer.recoveryIssues.isEmpty { Button("Review in Undo Log") { sidebar = .undo } }
            }
            if organizer.showRestoreAction { Button("Restore Last File") { Task { await organizer.undoLast(manager: manager) } } }
        } message: { Text(organizer.message ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: .showAddURL)) { _ in showingAdd = true }
        .onReceive(NotificationCenter.default.publisher(for: .toggleWatching)) { _ in
            if organizer.isWatching { organizer.pauseWatching() } else { organizer.startAutomaticSorting(manager: manager) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .undoLastMove)) { _ in Task { await organizer.undoLast(manager: manager) } }
        .onChange(of: manager.downloadDirectory) { _, newDirectory in
            torrentManager.defaultDestinationDirectory = newDirectory
            refreshFolders()
            if organizer.isWatching { organizer.startAutomaticSorting(manager: manager) }
        }
        .onChange(of: mediaEnabled) { _, _ in refreshFolders() }
        .onChange(of: organizer.folderRevision) { _, _ in refreshFolders() }
        .onChange(of: manager.downloads.count) { _, _ in refreshFolders() }
        .onChange(of: manager.downloads.filter(\.status.isActive).count) { _, active in
            NSApp.dockTile.badgeLabel = active > 0 ? String(active) : nil
            refreshFolders()
        }
    }


    private var emptyTransfers: some View {
        VStack(spacing: 14) {
            HolenMarkShape()
                .fill(Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme))
                .frame(width: 50, height: 50)
                .accessibilityHidden(true)
            if !search.isEmpty {
                Text("No matching downloads").font(Theme.headingFont(size: 23))
                Button("Clear search") { search = "" }
            } else if sidebar == .all {
                Text("Your first download").font(Theme.headingFont(size: 25))
                Text(Trial.enabled ? "Preview how Holen would organize four sample files." :
                     "Download a file from a connected browser or paste a link here.")
                    .foregroundStyle(.secondary)
                if Trial.enabled {
                    Button("Preview sample files") { showingTidy = true }
                } else {
                    Button("Add a link…") { showingAdd = true }
                }
            } else {
                Text("No downloads here").font(Theme.headingFont(size: 23))
                Button("Show all downloads") { sidebar = .all }
            }
        }
        .multilineTextAlignment(.center)
        .controlSize(.large)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Sidebar (matches the HTML preview: flat #F6F6F6, thin line icons, counts, 12.5 pt medium rows)

    private var categories: some View {
        let accent = Theme.accent(HolenAccentOption(rawValue: accentOption) ?? .amber, scheme: scheme)
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    sectionHeader("Transfers", first: true)
                    treeRow(.all, count: manager.downloads.count)
                    treeRow(.unfinished, count: manager.downloads.filter { $0.status != .completed }.count)
                    treeRow(.torrents, count: torrentManager.tasks.count)
                    treeRow(.finished, count: manager.downloads.filter { $0.status == .completed }.count)
                    if mediaEnabled {
                        treeRow(.media, count: manager.downloads.filter { SidebarItem.media.includes($0) }.count)
                    }
                    sectionHeader("Folders")
                    ForEach(confirmedFolders, id: \.self) { name in
                        let item = SidebarItem.folder(manager.downloadDirectory.appendingPathComponent(name, isDirectory: true))
                        treeRow(item, count: folderCounts[name] ?? 0)
                    }
                    sectionHeader("Organizer")
                    treeRow(.rules)
                    treeRow(.undo)
                }
                .padding(.horizontal, 8)
                .padding(.top, Theme.Metrics.toolbarHeight + 1)   // starts under the toolbar line, so "Transfers" shares a row with the "File Name" column header
                .padding(.bottom, 8)
            }
            Rectangle().fill(Theme.borderLine(scheme)).frame(height: 1)
            // Brand lives at the foot of the sidebar (like the account row in ChatGPT and Gemini), on the row-icon edge.
            HolenBrandHeader(accent: accent)
                .padding(.leading, 22)
                .frame(maxWidth: .infinity, minHeight: Theme.Metrics.inspectorHeight, maxHeight: Theme.Metrics.inspectorHeight, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
        .background(Theme.bgSidebar(scheme))
    }

    private func refreshFolders() {
        let root = manager.downloadDirectory
        let downloads = manager.downloads
        let showMedia = mediaEnabled
        Task {
            let rawConfirmed = await organizer.planner.confirmedFolderNames(in: root)
            let merged = SidebarFolders.mergedFolders(confirmed: rawConfirmed, mediaEnabled: showMedia)
            let counts = await Task.detached(priority: .utility) {
                var result: [String: Int] = [:]
                for name in merged {
                    result[name] = SidebarFolders.itemCount(forFolder: name, in: root, downloads: downloads)
                }
                return result
            }.value
            confirmedFolders = merged
            folderCounts = counts
        }
    }

    private func sectionHeader(_ title: String, first: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.textMuted(scheme))
            .padding(.leading, 14).padding(.trailing, 8)   // same x as the row icons below
            .frame(height: first ? Theme.Metrics.columnHeaderHeight : nil, alignment: .leading)   // first one centres on the column-header row
            .padding(.top, first ? 0 : 14).padding(.bottom, first ? 2 : 4)
    }

    private func treeRow(_ item: SidebarItem, count: Int = 0) -> some View {
        let active = sidebar == item
        return Button { sidebar = item } label: {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    HolenIcon(glyph: item.glyph, size: 14)
                        .foregroundStyle(active ? Theme.textPrimary(scheme) : Theme.textSecondary(scheme))
                    Text(item.title)
                }
                Spacer(minLength: 6)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(Theme.textSecondary(scheme))
                }
            }
            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
            .foregroundStyle(Theme.textPrimary(scheme))
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(maxWidth: .infinity, minHeight: Theme.Metrics.sidebarRowHeight, alignment: .leading)
            .background(active ? Theme.bgSelected(scheme) : .clear, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }


    // MARK: - Toolbar (every control is 32 pt tall with an 8 pt radius, on one centre line)

    private var sidebarToggle: some View {
        Button { sidebarCollapsed.toggle() } label: {
            HolenIcon(glyph: .sidebar, size: 16, lineWidth: 1.5)
                .foregroundStyle(Theme.textSecondary(scheme))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("\\", modifiers: .command)
        .help(sidebarCollapsed ? "Show Sidebar (⌘\\)" : "Hide Sidebar (⌘\\)")
        .accessibilityLabel(sidebarCollapsed ? "Show sidebar" : "Hide sidebar")
        .padding(.leading, 82).padding(.top, Theme.Metrics.toolbarHeight / 2 - 12)
    }

    private var toolbar: some View {
        let accent = HolenAccentOption(rawValue: accentOption) ?? .amber
        return ViewThatFits(in: .horizontal) {
            toolbarRow(accent: accent, labels: true)
            toolbarRow(accent: accent, labels: false)
        }
        .padding(.leading, sidebarCollapsed ? 112 : 12).padding(.trailing, 12)
        .frame(height: Theme.Metrics.toolbarHeight)
        .background(Theme.bgPage(scheme))
    }

    private func toolbarRow(accent: HolenAccentOption, labels: Bool) -> some View {
        HStack(spacing: 8) {
            ToolButton("Add", .add, showsTitle: labels, accent: accent) { showingAdd = true }
            if sidebar == .torrents {
                ToolButton("Resume", .resume, showsTitle: labels, enabled: selectedTorrents.contains(where: \.state.canResume)) {
                    for task in selectedTorrents { Task { await torrentManager.resume(id: task.id) } }
                }
                ToolButton("Pause", .pause, showsTitle: labels, enabled: selectedTorrents.contains(where: \.state.canPause)) {
                    for task in selectedTorrents { Task { await torrentManager.pause(id: task.id) } }
                }
                ToolButton("Stop All", .stop, showsTitle: labels, enabled: torrentManager.tasks.contains(where: \.state.canPause)) {
                    Task { await torrentManager.pauseAll() }
                }
                ToolButton("Delete", .clearDone, showsTitle: labels, enabled: !torrentSelection.isEmpty) {
                    let ids = torrentSelection
                    torrentSelection = []
                    for id in ids { Task { await torrentManager.remove(id: id, deleteData: false) } }
                }
                ToolButton("Clear", .delete, showsTitle: labels, enabled: torrentManager.tasks.contains { $0.state == .completed }) {
                    Task { await torrentManager.clearCompleted() }
                }
            } else {
                ToolButton("Resume", .resume, showsTitle: labels, enabled: selected.contains(where: \.status.canStart)) { selected.forEach { manager.resume($0.id) } }
                ToolButton("Pause", .pause, showsTitle: labels, enabled: selected.contains { $0.status.isActive || $0.status == .queued }) { selected.forEach { manager.pause($0.id) } }
                ToolButton("Stop All", .stop, showsTitle: labels, enabled: manager.downloads.contains { $0.status.isActive || $0.status == .queued }) { manager.pauseAll() }
                ToolButton("Delete", .clearDone, showsTitle: labels, enabled: !selection.isEmpty, helpText: "Delete selected downloads and move their files to Trash") { organizer.deleteDownloads(selection, manager: manager); selection = [] }
                ToolButton("Clear List", .delete, showsTitle: labels, enabled: manager.downloads.contains { $0.status == .completed }, helpText: "Remove completed downloads from this list only; their files stay where they are") { manager.remove(Set(manager.downloads.filter { $0.status == .completed }.map(\.id)), deleteFiles: false) }
            }
            Spacer(minLength: 8)
            ToolbarSearchField(text: $search, accent: Theme.accent(accent, scheme: scheme))
            Button {
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
                openSettings()
            } label: {
                HolenIcon(glyph: .settings, size: 16, lineWidth: 1.35)   // 2/24 stroke ratio of the Runeicons artwork
                    .foregroundStyle(Theme.textPrimary(scheme))
                    .frame(width: Theme.Metrics.toolbarControlHeight, height: Theme.Metrics.toolbarControlHeight)
                    .overlay(Capsule().strokeBorder(Theme.borderLine(scheme), lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
    }
}

/// Search starts as a 32 pt circle icon like Settings; a click (or ⌘F) opens it into a capsule field.
/// It folds back to the icon when focus leaves an empty field, and stays tinted while a filter is active.
private struct ToolbarSearchField: View {
    @Binding var text: String
    let accent: Color
    @State private var expanded = false
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    private var open: Bool { expanded || !text.isEmpty }

    var body: some View {
        Group {
            if open { field } else { iconButton }
        }
        .animation(.easeOut(duration: 0.15), value: open)
    }

    private var iconButton: some View {
        Button {
            expanded = true
            focused = true
        } label: {
            HolenIcon(glyph: .search, size: 16, lineWidth: 1.35)
                .foregroundStyle(Theme.textPrimary(scheme))
                .frame(width: Theme.Metrics.toolbarControlHeight, height: Theme.Metrics.toolbarControlHeight)
                .overlay(Capsule().strokeBorder(Theme.borderLine(scheme), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("f", modifiers: .command)
        .help("Search downloads (⌘F)")
        .accessibilityLabel("Search downloads")
    }

    private var field: some View {
        HStack(spacing: 6) {
            HolenIcon(glyph: .search, size: 14, lineWidth: 1.35)
                .foregroundStyle(Theme.textMuted(scheme))
            TextField("Search…", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($focused)
                .onExitCommand { text = ""; expanded = false; focused = false }
        }
        .padding(.horizontal, 12)
        .frame(width: 180, height: Theme.Metrics.toolbarControlHeight)
        .background(Theme.bgPage(scheme), in: Capsule())
        .overlay(Capsule().strokeBorder(focused || !text.isEmpty ? accent : Theme.borderLine(scheme), lineWidth: 1))
        .onAppear { focused = true }
        .onChange(of: focused) { _, isFocused in
            if !isFocused && text.isEmpty { expanded = false }
        }
        .accessibilityLabel("Search downloads")
    }
}

/// One standalone toolbar pill: same fill, hairline and 32 pt height for every action. Icon-only when the window is narrow.
private struct ToolButton: View {
    let title: String
    let glyph: HolenGlyph
    let showsTitle: Bool
    let enabled: Bool
    let accent: HolenAccentOption?   // non-nil: the one primary action, filled with the accent colour
    let helpText: String?
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    init(_ title: String, _ glyph: HolenGlyph, showsTitle: Bool, enabled: Bool = true, accent: HolenAccentOption? = nil, helpText: String? = nil, action: @escaping () -> Void) {
        self.accent = accent
        self.title = title
        self.glyph = glyph
        self.showsTitle = showsTitle
        self.enabled = enabled
        self.helpText = helpText
        self.action = action
    }

    private var fill: Color {
        if let accent {
            return Theme.accent(accent, scheme: scheme).opacity(hovering ? 0.88 : 1)
        }
        return hovering && enabled ? Theme.bgSelected(scheme) : Theme.bgSidebar(scheme)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                HolenIcon(glyph: glyph, size: 15, lineWidth: 1.75)
                if showsTitle { Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).fixedSize() }
            }
            .foregroundStyle(accent.map { Theme.textOnAccent($0, scheme: scheme) } ?? (enabled ? Theme.textPrimary(scheme) : Theme.textMuted(scheme)))
            .padding(.horizontal, showsTitle ? 13 : 9)
            .frame(minWidth: Theme.Metrics.toolbarControlHeight, minHeight: Theme.Metrics.toolbarControlHeight, maxHeight: Theme.Metrics.toolbarControlHeight)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(accent == nil ? Theme.borderLine(scheme) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .help(helpText ?? title)
        .accessibilityLabel(title)
        .accessibilityHint(helpText ?? "")
    }
}

/// Moves the red/yellow/green window buttons down so their centre sits on the toolbar's centre line.
/// The title bar is hidden, so AppKit parks them near the top edge; we enlarge their container instead.
private struct TrafficLightAligner: NSViewRepresentable {
    let centreY: CGFloat
    let leading: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = AlignerView()
        view.centreY = centreY
        view.leading = leading
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? AlignerView else { return }
        view.centreY = centreY
        view.leading = leading
        view.align()
    }

    final class AlignerView: NSView {
        var centreY: CGFloat = 25
        var leading: CGFloat = 14
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            // Like ChatGPT and Gemini: the green button fills the screen under the menu bar instead of entering full screen.
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.insert(.fullScreenNone)
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didExitFullScreenNotification, NSWindow.didDeminiaturizeNotification
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.align() }
            }
            // AppKit re-lays the buttons out on appearance changes; watch their frames and put them back.
            if let bar = window.standardWindowButton(.closeButton)?.superview?.superview {
                var watched: [NSView] = [bar]
                for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(type) { watched.append(button) }
                }
                for view in watched {
                    view.postsFrameChangedNotifications = true
                    observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in self?.align() })
                }
            }
            align()
            DispatchQueue.main.async { [weak self] in self?.align() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.align() }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func align() {
            guard let window, !window.styleMask.contains(.fullScreen),
                  let close = window.standardWindowButton(.closeButton),
                  let mini = window.standardWindowButton(.miniaturizeButton),
                  let zoom = window.standardWindowButton(.zoomButton),
                  let bar = close.superview?.superview else { return }
            let height = Theme.Metrics.toolbarHeight
            let barY = (bar.superview?.frame.height ?? window.frame.height) - height
            if bar.frame.height != height || bar.frame.origin.y != barY {
                bar.frame = NSRect(x: bar.frame.origin.x, y: barY, width: bar.frame.width, height: height)
            }
            let y = (height - close.frame.height) / 2 + (height / 2 - centreY)
            let spacing: CGFloat = 20
            // Standard window buttons expose no VoiceOver labels by default.
            close.setAccessibilityLabel("Close window")
            mini.setAccessibilityLabel("Minimize window")
            zoom.setAccessibilityLabel(window.isZoomed ? "Restore window size" : "Zoom window")
            for (index, button) in [close, mini, zoom].enumerated() {
                let target = NSPoint(x: leading + CGFloat(index) * spacing, y: y)
                if button.frame.origin != target { button.setFrameOrigin(target) }
            }
        }
    }
}
