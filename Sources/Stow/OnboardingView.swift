import AppKit
import MDMCore
import StowAppSupport
import StowOrganizer
import SwiftUI
import UserNotifications

struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case access, permissions, categories, browser, finishing

        var heading: String {
            switch self {
            case .access: "Welcome to Holen"
            case .permissions: "Permissions"
            case .categories: "Sort your Downloads"
            case .browser: "Connect your browser"
            case .finishing: "Finishing touches"
            }
        }
    }

    enum SortPhase {
        case idle, scanning, proposal, noAccess, empty, sorting, result, undone, skipped, failed
    }

    struct ProposalDraft: Identifiable {
        let id: String
        var name: String
        let originalName: String
        var selected = true
        var count: Int
        var examples: [String]
        var isOthers = false
        var isExisting = false
        var classifierDestinations: [String] = []
        var isAdded = false
    }

    let authStore: BridgeAuthStore
    let close: (Bool) -> Void

    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(\.colorScheme) private var scheme
    @AppStorage(OrganizerModel.onboardingKey) private var completed = false
    @AppStorage(OrganizerModel.watchDesktopKey) private var watchDesktopPreference = false
    @AppStorage(OrganizerModel.aiSortingKey) private var aiEnabledPreference = true

    @State private var step: Step = .access
    @State private var working = false
    @State private var error: String?
    @State private var watchDesktop = false
    // Dock default ON for new users (live gate passed on 33d2b09,
    // quality QA 17 Dec 2026); turn-off in Settings still restores.
    @State private var configureDock = true
    @State private var aiEnabled = true
    @State private var connected = false
    @State private var skipSorting = false
    @AppStorage("skippedSortingSetup") private var skipped = false

    @State private var downloadsAccessGranted = false
    @State private var notificationsBadge = "Not asked yet"
    @State private var notificationsAskable = false

    @State private var sortPhase: SortPhase = .idle
    @State private var census: FirstRunCensus?
    @State private var drafts: [ProposalDraft] = []
    @State private var sortCompleted = 0
    @State private var sortTotal = 0
    @State private var justMoved: String?
    @State private var sortResult: SweepApplyResult?
    @State private var sortPlan: SweepPlan?
    @State private var batchID: UUID?
    @State private var stayedDisplayCount = 0
    @State private var showStayedList = false
    @State private var undoRestoredCount = 0
    @State private var undoFailureCount = 0

    @State private var torrentMagnetInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentFileInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentBothDefault = false
    @State private var torrentSetting = false
    @State private var torrentFailed = false

    @State private var relocationDismissed = false
    @State private var relocationWorking = false
    @State private var relocationFailed = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var relocationReason: AppLaunchLocation.Reason? {
        guard !organizer.isIsolated else { return nil }
        return AppLaunchLocation.relocationReason(bundlePath: Bundle.main.bundlePath, homeDirectoryPath: NSHomeDirectory())
    }

    private var showRelocation: Bool {
        relocationReason != nil && !relocationDismissed
    }

    private var displayHeading: String {
        if showRelocation { return "Move Holen to Applications" }
        if step == .categories {
            switch sortPhase {
            case .sorting: return "Sorting your Downloads"
            case .result, .undone: return "Downloads sorted"
            default: return "Sort your Downloads"
            }
        }
        return step.heading
    }

    private var selectedSortCount: Int {
        drafts.filter(\.selected).reduce(0) { $0 + $1.count }
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ArrivalArt(stage: step.rawValue)
                    .frame(width: proxy.size.width * 0.41)
                    .clipped()
                VStack(alignment: .leading, spacing: 18) {
                    if !showRelocation {
                        HStack(spacing: 6) {
                            ForEach(Step.allCases, id: \.self) { item in
                                Capsule().fill(item.rawValue <= step.rawValue ? Color.primary : .secondary.opacity(0.25))
                                    .frame(width: 26, height: 4)
                            }
                            Text("\(step.rawValue + 1) of \(Step.allCases.count)").font(.callout).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(displayHeading).font(Theme.headingFont(size: 32)).accessibilityAddTraits(.isHeader)
                            if showRelocation {
                                relocationStep
                            } else {
                                switch step {
                                case .access: accessStep
                                case .permissions: permissionsStep
                                case .categories: sortStep
                                case .browser: browserStep
                                case .finishing: finishingStep
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                        .disabled(working)
                    }.id(step)
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle").font(.callout)
                    }
                    HStack {
                        leftAction
                        Spacer()
                        if working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                        nextAction.buttonStyle(.borderedProminent).tint(Color(hex: "254942"))
                            .keyboardShortcut(.defaultAction)
                    }.controlSize(.large).disabled(working)
                }
                // No fixed height cap: at the default window size the sort
                // proposal (heading + intro + every census row + notes) must
                // fit above the button bar without scrolling (QA 17 Dec:
                // the old 415pt cap pushed Others/Add-folder below the fold).
                .frame(maxWidth: 470, maxHeight: max(0, proxy.size.height - 80))
                .padding(.horizontal, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bgPage(scheme))
        .ignoresSafeArea(.container, edges: .top)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: step)
        .onAppear {
            watchDesktop = watchDesktopPreference
            aiEnabled = aiEnabledPreference
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if step == .permissions { refreshPermissions() }
            if step == .finishing { refreshTorrentDefaults() }
        }
    }

    @ViewBuilder private var leftAction: some View {
        if showRelocation {
            if relocationFailed {
                Button("Open Applications") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
                }
            } else {
                Button("Not now") { relocationDismissed = true }
            }
        } else if step == .categories && sortPhase == .sorting {
            EmptyView()
        } else if step == .access {
            Button("Skip sorting") {
                skipSorting = true
                error = nil
                step = .browser
            }
        } else if step == .categories && sortPhase == .result && batchID != nil {
            Button("Undo sort") { undoInitialSort() }
        } else if step == .categories && sortPhase == .proposal {
            HStack(spacing: 16) {
                Button("Back") { goBack() }
                Button("Skip sorting") {
                    skipSorting = true
                    error = nil
                    sortPhase = .skipped
                }
            }
        } else {
            Button("Back") { goBack() }
        }
    }

    private func goBack() {
        error = nil
        switch step {
        case .finishing: step = .browser
        case .browser: step = skipSorting ? .access : .categories
        case .categories: step = .permissions
        case .permissions: step = .access
        case .access: break
        }
    }

    // MARK: - Step 1: Welcome

    private var appLocationNotice: String? {
        guard !organizer.isIsolated else { return nil }
        let bundle = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let downloads = manager.downloadDirectory.standardizedFileURL.resolvingSymlinksInPath()
        if bundle.path.hasPrefix(downloads.path + "/") || bundle.path == downloads.path {
            return "Holen is running from Downloads. Drag it into Applications first, then open it again — that keeps it, and lets it become your default torrent app."
        }
        if bundle.path.hasPrefix("/Volumes/") {
            return "Holen is running from a disk image. Drag it into Applications first, then open it again — that keeps it, and lets it become your default torrent app."
        }
        return nil
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Holen sorts your downloads into folders, on this Mac.")
                .font(.system(size: 16)).lineSpacing(3)
            Label(organizer.isIsolated ? "Downloads · Temporary files" : manager.downloadDirectory.path, systemImage: "folder")
                .textSelection(.enabled)
            if let appLocationNotice {
                Label(appLocationNotice, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            #if !STOW_BETA
            if !organizer.isIsolated { Toggle("Also watch Desktop", isOn: $watchDesktop) }
            #endif
        }
    }

    // MARK: - Step 0: Move to Applications (pre-Welcome safety screen)

    private var relocationStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable().interpolation(.high)
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            Text("Move Holen to your Applications folder so permissions and default-app settings stick.")
                .font(.system(size: 16)).lineSpacing(3)
            if relocationFailed {
                Text("Couldn't move automatically. Drag Holen into Applications, then open it from there.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func moveToApplications() {
        relocationFailed = false
        relocationWorking = true
        working = true
        let source = Bundle.main.bundleURL
        let destination = AppRelocator.defaultDestination
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try AppRelocator.moveBundle(at: source, to: destination)
                }.value
                relocationWorking = false
                NSWorkspace.shared.openApplication(at: destination, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                try? await Task.sleep(for: .milliseconds(900))
                NSApp.terminate(nil)
            } catch {
                relocationWorking = false
                working = false
                relocationFailed = true
            }
        }
    }

    // MARK: - Step 2: Permissions (honest 3 rows, state-only badges)

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("All optional. Change these later in System Settings.")
                .font(.system(size: 16)).lineSpacing(3)
            permissionRow(
                icon: "folder",
                title: "Files & Folders",
                detail: "Reads Downloads and sorts new files.",
                badge: downloadsAccessGranted ? "Allowed" : "No access yet",
                actionTitle: downloadsAccessGranted ? nil : "Open Settings",
                pane: "Privacy_FilesAndFolders"
            )
            permissionRow(
                icon: "bell",
                title: "Notifications",
                detail: "Alerts you when a download finishes.",
                badge: notificationsBadge,
                actionTitle: notificationsAskable ? "Turn On…" : (notificationsBadge == "Allowed" ? nil : "Open Settings"),
                pane: "Privacy_Notifications",
                action: notificationsAskable ? { requestNotificationPermission() } : nil
            )
            permissionRow(
                icon: "lock.shield",
                title: "Full Disk Access",
                detail: "For folders outside your home folder.",
                badge: nil,
                actionTitle: "Open Settings",
                pane: "Privacy_AllFiles"
            )
            Text("macOS may also ask for Local Network access for torrents.")
                .font(Theme.captionFont).foregroundStyle(.secondary)
        }
        .onAppear { refreshPermissions() }
    }

    private func permissionRow(icon: String, title: String, detail: String, badge: String?, actionTitle: String?, pane: String, action: (() -> Void)? = nil) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let badge {
                Label(badge, systemImage: badge == "Allowed" ? "checkmark.circle.fill" : "circle")
                    .labelStyle(.titleOnly)
                    .font(Theme.captionFont).foregroundStyle(.secondary)
            }
            if let actionTitle {
                Button(actionTitle) {
                    if let action { action() } else { openSettingsPane(pane) }
                }
                .accessibilityLabel(actionTitle == "Turn On…" ? "Turn on notifications" : "Open Settings for \(title)")
            }
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async { refreshPermissions() }
        }
    }

    private func openSettingsPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func refreshPermissions() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                notificationsAskable = status == .notDetermined
                notificationsBadge = switch status {
                case .authorized, .provisional, .ephemeral: "Allowed"
                case .denied: "Off"
                default: "Not asked yet"
                }
            }
        }
        guard !downloadsAccessGranted else { return }
        Task {
            if (try? await organizer.planner.enableNewArrivals(in: manager.downloadDirectory)) != nil {
                downloadsAccessGranted = true
            }
        }
    }

    // MARK: - Step 3: Sort your Downloads (real census, 1-click reversible)

    @ViewBuilder private var sortStep: some View {
        switch sortPhase {
        case .idle, .scanning:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking through Downloads…").foregroundStyle(.secondary)
            }
        case .noAccess:
            VStack(alignment: .leading, spacing: 12) {
                Text("Holen can’t read Downloads yet")
                    .font(.system(size: 16, weight: .medium))
                Text("Allow Files & Folders access in System Settings, then come back here.")
                    .font(.system(size: 16)).lineSpacing(3)
                Button("Open Settings") { openSettingsPane("Privacy_FilesAndFolders") }
            }
        case .empty:
            Text("Downloads is empty. New downloads will be sorted as they arrive.")
                .font(.system(size: 16)).lineSpacing(3)
        case .proposal:
            proposalStep
        case .sorting:
            sortingStep
        case .result:
            resultStep
        case .undone:
            undoneStep
        case .skipped:
            Text("Fine. Your files stay put, and new downloads are still sorted.")
                .font(.system(size: 16)).lineSpacing(3)
        case .failed:
            VStack(alignment: .leading, spacing: 12) {
                Text("Holen couldn’t move these files.")
                    .font(.system(size: 16, weight: .medium))
                Text("Check Files & Folders access in System Settings, then try again.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Skip sorting") {
                    skipSorting = true
                    sortPhase = .skipped
                }
            }
        }
    }

    private func fileWord(_ count: Int) -> String { count == 1 ? "file" : "files" }

    private var proposalStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let census {
                Text("\(census.sortableCount) of \(census.totalFoundCount) \(fileWord(census.totalFoundCount)) can be sorted. Untick any folder to keep its files in Downloads.")
                    .font(.system(size: 16)).lineSpacing(3)
            }
            ForEach($drafts) { $draft in
                HStack(alignment: .top, spacing: 8) {
                    Toggle("Use \(draft.name)", isOn: $draft.selected).labelsHidden()
                        .accessibilityLabel("Include \(draft.name)")
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 8) {
                            TextField("Folder name", text: $draft.name).disabled(!draft.selected)
                                .accessibilityLabel("Folder name")
                            Spacer()
                            if !draft.isAdded {
                                Text("\(draft.count) \(fileWord(draft.count))" + (draft.isExisting ? " · existing folder" : ""))
                                    .font(Theme.captionFont).foregroundStyle(.secondary)
                            }
                        }
                        if draft.isOthers {
                            Text("Everything else. Rename or turn off.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else if !draft.examples.isEmpty {
                            Text(draft.examples.joined(separator: ", "))
                                .font(.callout).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }
            Button("+ Add folder") {
                let name = "New folder"
                drafts.append(ProposalDraft(
                    id: "added-" + UUID().uuidString, name: name, originalName: name,
                    count: 0, examples: [], isAdded: true
                ))
            }
            if let census {
                if census.stayedCount > 0 {
                    Text("\(census.stayedCount) \(fileWord(census.stayedCount)) stay: hidden, unfinished, or still being written.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if census.existingFolderCount > 0 {
                    Text("\(census.existingFolderCount) existing \(census.existingFolderCount == 1 ? "folder is" : "folders are") left as they are.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if census.isTruncated {
                    Text("Showing the first 20,000 files.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var sortingStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Moving files into folders. Nothing is deleted.")
                .font(.system(size: 16)).lineSpacing(3)
            Text("\(sortCompleted) of \(sortTotal) \(fileWord(sortTotal)) moved")
                .font(.callout).foregroundStyle(.secondary)
            ProgressView(value: Double(sortCompleted), total: Double(max(sortTotal, 1)))
                .accessibilityValue("\(sortCompleted) of \(sortTotal) files moved")
            if let justMoved {
                Text("Just moved: \(justMoved)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var movedFolderCounts: [(name: String, count: Int)] {
        guard let result = sortResult else { return [] }
        var counts: [String: Int] = [:]
        for move in result.moved {
            counts[move.destinationURL.deletingLastPathComponent().lastPathComponent, default: 0] += 1
        }
        let order = drafts.map { $0.name.lowercased() }
        return counts.keys.sorted { a, b in
            let ai = order.firstIndex(of: a.lowercased()) ?? Int.max
            let bi = order.firstIndex(of: b.lowercased()) ?? Int.max
            return ai != bi ? ai < bi : a.localizedStandardCompare(b) == .orderedAscending
        }.map { (name: $0, count: counts[$0] ?? 0) }
    }

    private var resultStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let result = sortResult {
                if result.failures.isEmpty && result.skippedGateOrChanged.isEmpty {
                    Text("Nothing was deleted.")
                        .font(.system(size: 16)).lineSpacing(3)
                } else {
                    Text("\(result.moved.count) sorted. \(result.failures.count + result.skippedGateOrChanged.count) couldn’t be moved.")
                        .font(.system(size: 16)).lineSpacing(3)
                }
                ForEach(movedFolderCounts, id: \.name) { row in
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                        Text(row.name)
                        Spacer()
                        Text("\(row.count) \(fileWord(row.count))").foregroundStyle(.secondary)
                    }
                }
                if stayedDisplayCount > 0 {
                    Button("\(stayedDisplayCount) stayed in Downloads. See which") {
                        showStayedList.toggle()
                    }
                    if showStayedList {
                        let items = stayedListItems
                        ForEach(Array(items.prefix(20).enumerated()), id: \.offset) { _, item in
                            Text("\(item.fileName) — \(item.reason)")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if items.count > 20 {
                            Text("…and \(items.count - 20) more")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("New downloads will be sorted automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var stayedListItems: [FirstRunStayedItem] {
        var items = census?.stayedItems ?? []
        if let result = sortResult {
            items += result.failures.map { FirstRunStayedItem(fileName: $0.item.sourceURL.lastPathComponent, reason: $0.errorDescription) }
            items += result.skippedGateOrChanged.map { FirstRunStayedItem(fileName: $0.sourceURL.lastPathComponent, reason: $0.reason) }
            items += result.skippedExcluded.map { FirstRunStayedItem(fileName: $0.sourceURL.lastPathComponent, reason: "Kept in Downloads") }
        }
        return items
    }

    private var undoneStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sort undone.")
                .font(.system(size: 16, weight: .medium))
            Text("\(undoRestoredCount) \(fileWord(undoRestoredCount)) are back in Downloads.")
                .font(.system(size: 16)).lineSpacing(3)
            if undoFailureCount > 0 {
                Text("\(undoFailureCount) \(fileWord(undoFailureCount)) changed since sorting and \(undoFailureCount == 1 ? "was" : "were") left in place.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("New downloads will still be sorted.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 4: Browser (unchanged)

    private var browserStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Send supported downloads straight to Holen. Keep Holen running and leave “Capture browser downloads” on in the extension.")
                .font(.system(size: 16)).lineSpacing(3)
            if organizer.isIsolated {
                Label("Browser connections are off in this trial.", systemImage: "lock")
            } else {
                BrowserSetupView(authStore: authStore) { connected = $0 }
                Text(connected ? "Try a download after setup and look for the file in Holen." :
                     "You can also connect later in Settings.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Step 5: Finishing touches (Dock + default torrent app)

    private var finishingStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Two optional extras. Change them later in Settings.")
                .font(.system(size: 16)).lineSpacing(3)
            if organizer.canOfferDockSetup {
                Toggle("Show Holen in the Dock", isOn: $configureDock)
                if configureDock {
                    dockGuideCard
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                } else {
                    Text("Your newest downloads in the Dock, even after they leave Downloads. Replaces the Downloads stack there; the Dock restarts briefly.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
            }
            Text("Torrent files and magnet links")
                .font(.system(size: 15, weight: .medium))
            Text("Torrents open paused until you press Resume.")
                .font(.system(size: 16)).lineSpacing(3)
            if !torrentManager.isHelperAvailable {
                Text("Torrents aren't available in this copy of Holen, so this can be skipped.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("Magnet links")
                    Spacer()
                    Text("Opened by \(TorrentDefaultHandler.handlerLabel(torrentMagnetInfo, ownBundleID: TorrentDefaultHandler.ownBundleID))")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text(".torrent files")
                    Spacer()
                    Text("Opened by \(TorrentDefaultHandler.handlerLabel(torrentFileInfo, ownBundleID: TorrentDefaultHandler.ownBundleID))")
                        .foregroundStyle(.secondary)
                }
                if torrentBothDefault {
                    Label("Holen is your default torrent app.", systemImage: "checkmark.circle.fill")
                } else {
                    Button(torrentSetting ? "Setting…" : "Set Holen as default") { makeDefaultTorrentApp() }
                        .disabled(torrentSetting || organizer.isIsolated)
                        .accessibilityLabel("Set Holen as the default torrent app")
                    if torrentFailed {
                        Text("macOS wouldn't let Holen change this. Move Holen to your Applications folder, then try again.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { refreshTorrentDefaults() }
        .task { await torrentManager.refreshHelperAvailability() }
    }

    /// Presentify-style visual guide for the Dock swap: the Downloads
    /// stack becomes the Holen tile (Holen icon in front). Shown only
    /// while the Dock option is on.
    private var dockGuideCard: some View {
        HStack(alignment: .center, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 4) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.22))
                        Image(systemName: "tray.and.arrow.down.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                    }.frame(width: 40, height: 40)
                    Text("Downloads").font(.caption2).foregroundStyle(.secondary)
                }
                Image(systemName: "arrow.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 13)
                VStack(spacing: 4) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(LinearGradient(colors: [Color(hex: "F59E0B"), Color(hex: "E07B00")], startPoint: .top, endPoint: .bottom))
                        StowMarkShape().fill(.white).frame(width: 20, height: 20)
                    }
                    .frame(width: 40, height: 40)
                    .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color(hex: "F59E0B"), lineWidth: 2) }
                    .shadow(color: Color(hex: "F59E0B").opacity(0.45), radius: 6, y: 2)
                    Text("Holen").font(.caption2.weight(.semibold))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Your downloads live here now.").font(.system(size: 15, weight: .semibold))
                Text("Click Holen in the Dock to see your newest downloads, sorted and ready.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background { RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.055)) }
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.12), lineWidth: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Holen replaces the Downloads stack in your Dock. Click Holen in the Dock to see your newest downloads.")
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: configureDock)
    }

    private func refreshTorrentDefaults() {
        torrentMagnetInfo = TorrentDefaultHandler.currentMagnetHandler()
        torrentFileInfo = TorrentDefaultHandler.currentTorrentHandler()
        torrentBothDefault = TorrentDefaultHandler.isDefaultNow()
    }

    private func makeDefaultTorrentApp() {
        torrentSetting = true
        torrentFailed = false
        Task {
            let outcome = await TorrentDefaultHandler.makeDefaultAndPoll()
            refreshTorrentDefaults()
            if !outcome.anySet && !torrentBothDefault { torrentFailed = true }
            torrentSetting = false
        }
    }

    // MARK: - Footer primary action

    @ViewBuilder private var nextAction: some View {
        if showRelocation {
            Button(relocationFailed ? "Continue for now" : (relocationWorking ? "Moving\u{2026}" : "Move and continue")) {
                if relocationFailed {
                    relocationDismissed = true
                } else {
                    moveToApplications()
                }
            }
        } else {
        switch step {
        case .access:
            Button("Allow folder access", action: grantAccess)
        case .permissions:
            Button("Continue") { scanCategories() }
        case .categories:
            categoriesAction
        case .browser:
            Button("Continue") { step = .finishing }
        case .finishing:
            Button(connected || organizer.isIsolated ? "Open Holen" : "Finish") { finishOnboarding() }
        }
        }
    }

    @ViewBuilder private var categoriesAction: some View {
        switch sortPhase {
        case .idle, .scanning:
            Button("Looking through Downloads…") {}.disabled(true)
        case .proposal:
            if selectedSortCount == 0 {
                Button("Continue") { step = .browser }
            } else {
                Button("Sort \(selectedSortCount) \(fileWord(selectedSortCount))") { performInitialSort() }
            }
        case .empty, .noAccess, .skipped, .result, .undone:
            Button("Continue") {
                connected = false
                if sortPhase == .noAccess || sortPhase == .skipped { skipSorting = true }
                step = .browser
            }
        case .sorting:
            Button("Sorting…") {}.disabled(true)
        case .failed:
            Button("Try again") { performInitialSort() }
        }
    }

    // MARK: - Actions

    private func grantAccess() {
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                try await organizer.planner.enableNewArrivals(in: manager.downloadDirectory)
                if watchDesktop {
                    try await organizer.planner.enableNewArrivals(in: organizer.desktopDirectory)
                }
                skipSorting = false
                downloadsAccessGranted = true
                sortPhase = .idle
                census = nil
                drafts = []
                sortResult = nil
                batchID = nil
                step = .permissions
            } catch {
                self.error = "Holen couldn’t read or save access to the folder. Check Files & Folders access in System Settings and try again."
            }
        }
    }

    private func scanCategories() {
        error = nil
        sortPhase = .scanning
        step = .categories
        working = true
        Task {
            defer { working = false }
            await readCensus()
        }
    }

    private func readCensus() async {
        do {
            let found = try await organizer.planner.firstRunCensus(in: manager.downloadDirectory)
            census = found
            drafts = found.proposals.map {
                ProposalDraft(
                    id: $0.id, name: $0.name, originalName: $0.name,
                    count: $0.count, examples: $0.examples,
                    isOthers: $0.isOthers, isExisting: $0.isExistingFolder,
                    classifierDestinations: $0.classifierDestinations
                )
            }
            sortResult = nil
            sortPlan = nil
            batchID = nil
            showStayedList = false
            if found.totalFoundCount == 0 {
                sortPhase = .empty
            } else {
                sortPhase = .proposal
            }
        } catch {
            sortPhase = .noAccess
        }
    }

    private func performInitialSort() {
        guard let census else { return }
        let selected = drafts.filter(\.selected)
        let names = selected.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard CategorySuggestions.validated(names, limit: max(names.count, 1), allowTypeTitles: true).count == names.count,
              names.allSatisfy({ Layer1Classifier.sanitizeFolderName($0) == $0 }) else {
            error = "Folder names can’t be empty or contain “/”."
            return
        }
        error = nil
        var mappings: [String: String] = [:]
        var othersName: String?
        for draft in selected {
            let chosen = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if draft.isOthers {
                othersName = chosen
            } else if draft.isAdded {
                mappings[chosen] = chosen
            } else {
                for destination in draft.classifierDestinations {
                    mappings[destination] = chosen
                }
            }
        }
        let tickedExisting = selected
            .filter { $0.isExisting && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare($0.originalName) == .orderedSame }
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        let tickedNames = Set(names.map { $0.lowercased() })

        sortPhase = .sorting
        sortCompleted = 0
        justMoved = nil
        showStayedList = false
        Task {
            do {
                try await organizer.planner.confirmFirstRunFolders(
                    census: census, mappings: mappings, othersFolderName: othersName,
                    tickedExistingFolderNames: tickedExisting
                )
                var plan = await organizer.planner.preview(in: manager.downloadDirectory, useAI: false)
                for index in plan.items.indices where !tickedNames.contains(plan.items[index].destinationFolderName.lowercased()) {
                    plan.items[index].isIncluded = false
                }
                sortTotal = plan.includedItems.count
                sortCompleted = 0
                let result = await organizer.planner.apply(
                    plan,
                    approvedExistingFolders: Set(tickedExisting.map { manager.downloadDirectory.appendingPathComponent($0) }),
                    markFirstPreviewComplete: false,
                    onProgress: { completed, total, just in
                        Task { @MainActor in
                            sortCompleted = completed
                            sortTotal = total
                            if let just { justMoved = just }
                        }
                    }
                )
                batchID = result.batchID
                sortResult = result
                sortPlan = plan
                let union = census.totalFoundCount - result.moved.count
                stayedDisplayCount = max(0, union)
                await organizer.seedRecentDownloads(urls: result.moved.map(\.destinationURL))
                skipSorting = false
                sortPhase = result.moved.isEmpty && plan.includedItems.count > 0 ? .failed : .result
            } catch {
                sortPhase = .failed
                self.error = "Holen couldn’t sort those files. Check the names or scan again if a folder changed."
            }
        }
    }

    private func undoInitialSort() {
        guard let batchID else { return }
        working = true
        Task {
            defer { working = false }
            let outcome = await organizer.undoBatch(batchID: batchID, manager: manager)
            if outcome.restored == 0 && outcome.failures.isEmpty {
                error = "Holen couldn’t undo that sort. Check Undo Log in the main window."
                return
            }
            undoRestoredCount = outcome.restored
            undoFailureCount = outcome.failures.count
            sortPhase = .undone
        }
    }

    private func finishOnboarding() {
        working = true
        Task {
            defer { working = false }
            aiEnabledPreference = aiEnabled
            await organizer.configureAI(enabled: aiEnabled)
            watchDesktopPreference = watchDesktop
            organizer.watchDesktop = watchDesktop
            if !downloadsAccessGranted {
                _ = try? await organizer.planner.enableNewArrivals(in: manager.downloadDirectory)
                downloadsAccessGranted = true
                if watchDesktop {
                    _ = try? await organizer.planner.enableNewArrivals(in: organizer.desktopDirectory)
                }
            }
            organizer.onboardingComplete = true
            organizer.requestAutomaticSorting(manager: manager)
            if configureDock && organizer.canOfferDockSetup {
                do { _ = try await organizer.setDockEnabled(true) }
                catch { organizer.message = "Holen couldn't update the Dock, so your Dock is unchanged. You can try again in Settings → General." }
            }
            skipped = false
            completed = true
            close(false)
        }
    }
}
/// A folded paper glider follows the user across the three steps.
private struct ArrivalArt: View {
    let stage: Int

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let end = CGPoint(x: w * (0.36 + 0.13 * CGFloat(stage)), y: h * (0.46 - 0.04 * CGFloat(stage)))
            let planeWidth = min(96, w * 0.22)
            // Keep the plane inside the pane at later stages (it used to
            // clip at the seam once the window was enlarged).
            let planeX = min(end.x + 25, w - planeWidth / 2 - 8)
            ZStack {
                LinearGradient(colors: [Color(hex: "F9EBD5"), Color(hex: "FFB05A")], startPoint: .top, endPoint: .bottom)
                Circle().fill(Color(hex: "FFF4CE")).frame(width: w * 0.49).position(x: w * 0.76, y: h * 0.62)
                Canvas { context, size in
                    for (i, color) in ["E89650", "B85836", "38625C", "163F3A"].enumerated() {
                        let y = h * (0.59 + CGFloat(i) * 0.095)
                        let dy = i.isMultiple(of: 2) ? h * 0.16 : -h * 0.15
                        var ridge = Path()
                        ridge.move(to: CGPoint(x: 0, y: y - dy / 2))
                        ridge.addCurve(to: CGPoint(x: w, y: y + dy / 2),
                                       control1: CGPoint(x: w * 0.38, y: y - dy),
                                       control2: CGPoint(x: w * 0.62, y: y + dy))
                        ridge.addLine(to: CGPoint(x: w, y: h))
                        ridge.addLine(to: CGPoint(x: 0, y: h))
                        ridge.closeSubpath()
                        context.fill(ridge, with: .color(Color(hex: color)))
                    }
                }
                Path { path in
                    path.move(to: CGPoint(x: -10, y: h * 0.31))
                    path.addCurve(to: end, control1: CGPoint(x: 0.12 * w, y: h * 0.32),
                                  control2: CGPoint(x: end.x - 0.24 * w, y: end.y + h * 0.14))
                }.stroke(.black.opacity(0.52), style: StrokeStyle(lineWidth: 1.6, dash: [5, 6]))
                Image(systemName: "paperplane.fill").resizable().scaledToFit()
                    .foregroundStyle(.white).shadow(color: .brown.opacity(0.35), radius: 5, y: 6)
                    .frame(width: planeWidth)
                    .rotationEffect(.degrees(14)).position(x: planeX, y: end.y - 20)
                HStack(spacing: 10) {
                    StowMarkShape().frame(width: 38, height: 38)
                    Text("Holen").font(Theme.wordmarkFont(size: 38))
                }.foregroundStyle(Color(hex: "163F3A")).position(x: w / 2, y: h * 0.18)
            }
        }.accessibilityHidden(true)
    }
}
