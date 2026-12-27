import AppKit
import HolenCore
import HolenAppSupport
import HolenOrganizer
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Onboarding v2 (620 × 520 single-window setup)

struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case access, permissions, categories, browser, finishing

        var heading: String {
            switch self {
            case .access: "Welcome to Holen"
            case .permissions: "Permissions"
            case .categories: "Sort your Downloads"
            case .browser: "Connect your browser"
            case .finishing: "Start from your Dock"
            }
        }
    }

    enum SortPhase: Equatable {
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

    struct DropJob: Equatable {
        let fileName: String
        let folder: String
        let bucketIndex: Int
    }

    struct ActiveDrop: Identifiable {
        let id = UUID()
        let fileName: String
        let folder: String
        let bucketIndex: Int
        var flying = false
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
    @State private var censusProgress: (checked: Int, total: Int)?
    @State private var census: FirstRunCensus?
    @State private var drafts: [ProposalDraft] = []
    @State private var sortCompleted = 0
    @State private var sortTotal = 0
    @State private var preparingSort = false
    @State private var justMoved: String?
    @State private var sortResult: SweepApplyResult?
    @State private var sortPlan: SweepPlan?
    @State private var onboardingFolderPlan: FolderTidyPlan?
    @State private var includeExistingFolders = true
    @State private var folderApplyResult: FolderTidyApplyResult?
    @State private var batchID: UUID?
    @State private var stayedDisplayCount = 0
    @State private var showStayedList = false
    @State private var undoRestoredCount = 0
    @State private var undoFailureCount = 0

    // Sorting stage animation state (confirmed moves only).
    @State private var bucketNames: [String] = []
    @State private var bucketCounts: [String: Int] = [:]
    @State private var pendingDropJobs: [DropJob] = []
    @State private var activeDrops: [ActiveDrop] = []
    @State private var dropPumpRunning = false
    @State private var pulseFolder: String?
    @State private var latestMovedFileName = ""
    @State private var showAllTidyToast = false

    @State private var torrentMagnetInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentFileInfo = TorrentDefaultHandler.HandlerInfo(bundleID: nil, displayName: nil)
    @State private var torrentBothDefault = false
    @State private var torrentSetting = false
    @State private var torrentFailed = false

    @State private var relocationDismissed = false
    @State private var relocationWorking = false
    @State private var relocationFailed = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var palette: OnbPalette { OnbPalette(scheme: scheme) }

    private var relocationReason: AppLaunchLocation.Reason? {
        guard !organizer.isIsolated else { return nil }
        return AppLaunchLocation.relocationReason(bundlePath: Bundle.main.bundlePath, homeDirectoryPath: NSHomeDirectory())
    }

    private var showRelocation: Bool {
        relocationReason != nil && !relocationDismissed
    }

    private var selectedFolderCount: Int {
        guard includeExistingFolders else { return 0 }
        return onboardingFolderPlan?.actionableItems.count ?? 0
    }

    private var selectedSortCount: Int {
        drafts.filter(\.selected).reduce(0) { $0 + $1.count }
    }

    private var totalSelectedSortCount: Int {
        selectedSortCount + selectedFolderCount
    }

    var body: some View {
        GeometryReader { proxy in
        ZStack(alignment: .bottom) {
            palette.bg.ignoresSafeArea()

            if step == .access && !showRelocation {
                RadialGradient(
                    colors: [palette.amber.opacity(scheme == .dark ? 0.20 : 0.10), .clear],
                    center: .center, startRadius: 0, endRadius: 260
                )
                .frame(width: 540, height: 320)
                .blur(radius: 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .offset(y: -86)
                .allowsHitTesting(false)
            }

            if showRelocation {
                relocationPage
            } else {
                switch step {
                case .access:
                    standardPage(stepNumber: 1) {
                        accessPageContent
                    } leading: {
                        Button("Skip sorting") {
                            skipSorting = true
                            error = nil
                            step = .browser
                        }
                        .buttonStyle(OnbQuietButtonStyle(palette: palette))
                    } trailing: {
                        Button("Allow folder access", action: grantAccess)
                            .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                            .keyboardShortcut(.defaultAction)
                    }
                case .permissions:
                    standardPage(stepNumber: 2) {
                        permissionsPageContent
                    } leading: {
                        Button("Back") { goBack() }
                            .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
                    } trailing: {
                        Button("Continue") { scanCategories() }
                            .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                            .keyboardShortcut(.defaultAction)
                    }
                case .categories:
                    standardPage(stepNumber: 3) {
                        sortPageContent
                    } leading: {
                        sortLeadingActions
                    } trailing: {
                        sortPrimaryAction
                    }
                case .browser:
                    standardPage(stepNumber: 4) {
                        browserPageContent
                    } leading: {
                        Button("Back") { goBack() }
                            .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
                    } trailing: {
                        Button("Continue") { step = .finishing }
                            .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                            .keyboardShortcut(.defaultAction)
                    }
                case .finishing:
                    finishingPage
                }
            }

            if showAllTidyToast {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.success)
                    Text("All tidy.")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.primary)
                }
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(palette.surface))
                .overlay(Capsule().stroke(palette.hairline, lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                .padding(.bottom, 74)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea(.container, edges: .top)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: step)
        .onAppear {
            watchDesktop = watchDesktopPreference
            aiEnabled = aiEnabledPreference
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if step == .permissions { refreshPermissions() }
            if step == .finishing { refreshTorrentDefaults() }
        }
    }

    // MARK: - Shared page chrome

    @ViewBuilder
    private var sortLeadingActions: some View {
        if preparingSort || sortPhase == .sorting {
            EmptyView()
        } else if case .result = sortPhase, batchID != nil {
            Button("Undo sort") { undoInitialSort() }
                .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
        } else if case .proposal = sortPhase {
            Button("Back") { goBack() }
                .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
            Button("Skip sorting") {
                skipSorting = true
                error = nil
                sortPhase = .skipped
            }
            .buttonStyle(OnbQuietButtonStyle(palette: palette))
        } else {
            Button("Back") { goBack() }
                .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
        }
    }

    @ViewBuilder
    private var sortPrimaryAction: some View {
        switch sortPhase {
        case .idle, .scanning:
            EmptyView()
        case .proposal:
            if preparingSort {
                ProgressView().controlSize(.small).accessibilityLabel("Preparing selected files")
                Text("Preparing sort…").foregroundStyle(palette.secondary)
            } else if totalSelectedSortCount == 0 {
                Button("Continue") { step = .browser }
                    .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                    .keyboardShortcut(.defaultAction)
            } else {
                let buttonTitle: String = {
                    if selectedSortCount > 0 && selectedFolderCount > 0 {
                        return "Sort \(selectedSortCount) \(fileWord(selectedSortCount)) & \(selectedFolderCount) \(folderWord(selectedFolderCount))"
                    } else if selectedFolderCount > 0 {
                        return "Sort \(selectedFolderCount) \(folderWord(selectedFolderCount))"
                    }
                    return "Sort \(selectedSortCount) \(fileWord(selectedSortCount))"
                }()
                Button(buttonTitle) { performInitialSort() }
                    .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                    .keyboardShortcut(.defaultAction)
            }
        case .sorting:
            Text("Sorting…")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.muted)
        case .failed:
            Button("Try again") { performInitialSort() }
                .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                .keyboardShortcut(.defaultAction)
        case .empty, .noAccess, .skipped, .result, .undone:
            Button("Continue") {
                connected = false
                if sortPhase == .noAccess || sortPhase == .skipped { skipSorting = true }
                step = .browser
            }
            .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
            .keyboardShortcut(.defaultAction)
        }
    }

    private func standardPage<Content: View, Leading: View, Trailing: View>(
        stepNumber: Int,
        @ViewBuilder content: () -> Content,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        VStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(hex: "F87171"))
                    .padding(.horizontal, 28)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Rectangle().fill(palette.hairline).frame(height: 1)
            HStack(spacing: 10) {
                ProgressDots(current: stepNumber, total: Step.allCases.count, palette: palette)
                Spacer(minLength: 8)
                leading()
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                trailing()
            }
            .padding(.horizontal, 24)
            .frame(height: 58)
        }
    }

    private func pageTitle(_ text: String, size: CGFloat = 22) -> some View {
        Text(text)
            .font(Theme.headingFont(size: size))
            .foregroundStyle(palette.primary)
            .accessibilityAddTraits(.isHeader)
    }

    private func fileWord(_ count: Int) -> String { count == 1 ? "file" : "files" }
    private func folderWord(_ count: Int) -> String { count == 1 ? "folder" : "folders" }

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

    private var accessPageContent: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            OnbAppIcon(size: 68)
                .padding(.bottom, 14)
            pageTitle("Welcome to Holen", size: 26)
            Text("A Mac download manager with torrents built in.\nYour Downloads folder stays tidy.")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.top, 6)

            HStack(spacing: 0) {
                featureCell(icon: "arrow.down.circle", label: "Download manager")
                Rectangle().fill(palette.hairline).frame(width: 1, height: 22)
                featureCell(icon: "arrow.up.arrow.down.circle", label: "Torrents, built in")
                Rectangle().fill(palette.hairline).frame(width: 1, height: 22)
                featureCell(icon: "folder", label: "Auto-sort")
            }
            .frame(maxWidth: 470)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
            .padding(.top, 20)

            HStack(spacing: 7) {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                Text("Watches ~/Downloads · Existing folders untouched · 1-click Undo")
                    .font(.system(size: 11.5))
            }
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface.opacity(0.7)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.hairline, lineWidth: 1))
            .padding(.top, 8)

            #if !HOLEN_BETA
            if !organizer.isIsolated {
                Toggle("Also watch Desktop", isOn: $watchDesktop)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.muted)
                    .padding(.top, 10)
            }
            #endif

            if let appLocationNotice {
                Label(appLocationNotice, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 28)
        .padding(.top, 34)
    }

    private func featureCell(icon: String, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.amber)
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Step 0: Move to Applications (pre-Welcome safety screen)

    private var relocationMessage: String {
        switch relocationReason {
        case .downloadsFolder:
            return "Holen is running from Downloads. Moving it to Applications keeps it there and lets permissions and default-app settings stick."
        case .appTranslocation:
            return "macOS opened Holen from a temporary location. Moving it to Applications prevents macOS from resetting your folder permissions on restart."
        default:
            return "Holen is running from a disk image. Moving it to Applications prevents macOS from resetting your folder permissions on restart."
        }
    }

    private var relocationPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 16) {
                OnbAppIcon(size: 64)
                Image(systemName: "arrow.right")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(palette.amber)
                Image(nsImage: NSWorkspace.shared.icon(forFile: "/Applications"))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 68, height: 68)
                    .accessibilityHidden(true)
            }
            pageTitle("Move Holen to Applications", size: 26)
                .padding(.top, 14)
            Text(relocationFailed
                 ? "Couldn't move automatically. Drag Holen into Applications, then open it from there."
                 : relocationMessage)
                .font(.system(size: 13))
                .foregroundStyle(palette.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 430)
                .padding(.top, 6)

            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondary)
                Text("Copies to /Applications/Holen.app")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.primary)
                Spacer(minLength: 8)
                Text("Relaunches cleanly")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: 390)
            .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.hairline, lineWidth: 1))
            .padding(.top, 16)
            Spacer(minLength: 0)

            Rectangle().fill(palette.hairline).frame(height: 1)
            HStack(spacing: 10) {
                Text("Pre-setup check")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.muted)
                Spacer()
                relocationLeadingButton
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                relocationPrimaryButton
            }
            .padding(.horizontal, 24)
            .frame(height: 58)
        }
        .padding(.top, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var relocationLeadingButton: some View {
        if relocationFailed {
            Button("Open Applications") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
            }
            .buttonStyle(OnbQuietButtonStyle(palette: palette))
        } else {
            Button("Skip for now") { relocationDismissed = true }
                .buttonStyle(OnbQuietButtonStyle(palette: palette))
        }
    }

    @ViewBuilder private var relocationPrimaryButton: some View {
        Button(relocationFailed ? "Continue for now" : (relocationWorking ? "Moving…" : "Move & Relaunch")) {
            if relocationFailed {
                relocationDismissed = true
            } else {
                moveToApplications()
            }
        }
        .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
        .keyboardShortcut(.defaultAction)
        .disabled(relocationWorking)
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

    // MARK: - Step 2: Permissions (honest 3 rows, grouped list)

    private var permissionsPageContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("Permissions")
            Text("All optional. You can change any of these later in System Settings.")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondary)
                .padding(.top, 4)

            VStack(spacing: 0) {
                permissionRow(
                    icon: "folder.fill", tint: palette.success,
                    title: "Files & Folders",
                    detail: "Reads Downloads and moves finished files into folders you approve."
                ) {
                    if downloadsAccessGranted {
                        Label("Allowed", systemImage: "checkmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.success)
                    } else {
                        Button("Open Settings") { openSettingsPane("Privacy_FilesAndFolders") }
                            .buttonStyle(OnbSmallButtonStyle(palette: palette))
                            .accessibilityLabel("Open Settings for Files & Folders")
                    }
                }
                Rectangle().fill(palette.hairline).frame(height: 1)
                permissionRow(
                    icon: "bell.fill", tint: palette.amber,
                    title: "Notifications",
                    detail: notificationsBadge == "Off"
                        ? "In System Settings → Notifications, turn on “Allow notifications” for Holen."
                        : "Quiet alert when a download finishes, with one-click Undo."
                ) {
                    if notificationsBadge == "Allowed" {
                        Label("Allowed", systemImage: "checkmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.success)
                    } else {
                        HStack(spacing: 8) {
                            Text(notificationsBadge)
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.muted)
                            Button(notificationsAskable ? "Turn On…" : "Open Settings") {
                                if notificationsAskable { requestNotificationPermission() }
                                else { openNotificationsSettings() }
                            }
                            .buttonStyle(OnbSmallButtonStyle(palette: palette))
                            .help(notificationsAskable
                                ? "Ask macOS for permission to show download-finished alerts."
                                : "Opens System Settings → Notifications. Turn on “Allow notifications” for Holen.")
                            .accessibilityLabel(notificationsAskable ? "Turn on notifications" : "Open Settings for Notifications")
                        }
                    }
                }
                Rectangle().fill(palette.hairline).frame(height: 1)
                permissionRow(
                    icon: "checkmark.shield.fill", tint: palette.secondary,
                    title: "Full Disk Access",
                    detail: "Only needed for folders outside your home folder. In Privacy & Security, click Full Disk Access."
                ) {
                    Button("Open Settings") { openSettingsPane("Privacy_AllFiles") }
                        .buttonStyle(OnbSmallButtonStyle(palette: palette))
                        .help("Opens System Settings → Privacy & Security. Click Full Disk Access to add Holen (Apple no longer lets apps jump straight inside it on macOS 27.3+).")
                        .accessibilityLabel("Open Settings for Full Disk Access")
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
            .padding(.top, 18)

            Text("macOS may also ask for Local Network access if you use torrents.")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.muted)
                .padding(.top, 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 34)
        .onAppear { refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Returning from System Settings: pick up the new badge.
            refreshNotificationBadge()
        }
    }

    private func permissionRow<Trailing: View>(
        icon: String, tint: Color, title: String, detail: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(tint.opacity(scheme == .dark ? 0.16 : 0.14))
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(tint)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.primary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async { refreshPermissions() }
        }
    }

    private func openNotificationsSettings() {
        // Notifications live in their own Settings pane, not under Privacy &
        // Security: the security-pane anchor just lands on the Privacy root
        // page, where Holen does not appear (verified live 18 Dec).
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    private func openSettingsPane(_ pane: String) {
        // macOS 27.3+ removed direct deep-linking into Full Disk Access
        // (`Privacy_AllFiles`), so both schemes land on Privacy & Security.
        // Prefer the modern ExtensionKit identifier and fall back to legacy.
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)",
            "x-apple.systempreferences:com.apple.preference.security?\(pane)",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func refreshPermissions() {
        refreshNotificationBadge()
        guard !downloadsAccessGranted else { return }
        Task {
            if (try? await organizer.planner.enableNewArrivals(in: manager.downloadDirectory)) != nil {
                downloadsAccessGranted = true
            }
        }
    }

    private func refreshNotificationBadge() {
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
    }

    // MARK: - Step 3: Sort your Downloads (real census, 1-click reversible)

    private var sortHeadingTitle: String {
        switch sortPhase {
        case .idle, .scanning: "Suggesting folders"
        case .sorting: "Sorting your Downloads"
        case .result: "Downloads sorted"
        case .undone: "Sort undone"
        default: "Sort your Downloads"
        }
    }

    @ViewBuilder private var sortStatusCapsule: some View {
        switch sortPhase {
        case .proposal:
            statusCapsule("Preview · No files moved yet", icon: "eye", color: palette.amber)
        case .result:
            if let result = sortResult, result.failures.isEmpty && result.skippedGateOrChanged.isEmpty {
                statusCapsule("Nothing was deleted", icon: "checkmark.circle.fill", color: palette.success)
            } else {
                statusCapsule("Some files stayed", icon: "exclamationmark.circle.fill", color: palette.amber)
            }
        default:
            EmptyView()
        }
    }

    private func statusCapsule(_ text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .medium))
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(color.opacity(0.10)))
        .overlay(Capsule().stroke(color.opacity(0.30), lineWidth: 1))
    }

    private var sortPageContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                pageTitle(sortHeadingTitle)
                Spacer(minLength: 6)
                sortStatusCapsule
            }
            switch sortPhase {
            case .idle, .scanning:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(censusProgress.map { "Checking your files \($0.checked) of \($0.total)" } ?? "Checking your files…").foregroundStyle(palette.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .noAccess:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Holen can’t read Downloads yet")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.primary)
                    Text("Allow Files & Folders access in System Settings, then come back here.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                    Button("Open Settings") { openSettingsPane("Privacy_FilesAndFolders") }
                        .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
                }
                Spacer(minLength: 0)
            case .empty:
                Text("Downloads is empty. New downloads will be sorted as they arrive.")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.secondary)
                Spacer(minLength: 0)
            case .proposal:
                proposalContent.disabled(preparingSort)
            case .sorting:
                SortingStageView(
                    completed: sortCompleted,
                    total: sortTotal,
                    currentFile: latestMovedFileName,
                    buckets: bucketNames,
                    counts: bucketCounts,
                    activeDrops: activeDrops,
                    pulseFolder: pulseFolder,
                    palette: palette,
                    reduceMotion: reduceMotion
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .result:
                resultContent
            case .undone:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Sort undone.")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.primary)
                    Text("\(undoRestoredCount) \(fileWord(undoRestoredCount)) are back in Downloads.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondary)
                    if undoFailureCount > 0 {
                        Text("\(undoFailureCount) \(fileWord(undoFailureCount)) changed since sorting and \(undoFailureCount == 1 ? "was" : "were") left in place.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.muted)
                    }
                    Text("New downloads will still be sorted.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.muted)
                }
                Spacer(minLength: 0)
            case .skipped:
                Text("Fine. Your files stay put, and new downloads are still sorted.")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.secondary)
                Spacer(minLength: 0)
            case .failed:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Holen couldn’t move these files.")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.primary)
                    Text("Check Files & Folders access in System Settings, then try again.")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 28)
        .padding(.top, 34)
        .padding(.bottom, 10)
    }

    private var proposalContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let census {
                let folderCount = onboardingFolderPlan?.actionableItems.count ?? 0
                if census.totalFoundCount > 0 && folderCount > 0 {
                    Text("\(census.sortableCount) \(fileWord(census.sortableCount)) and \(folderCount) existing \(folderWord(folderCount)) ready to organize. Click a folder name to rename, or untick to leave it in Downloads.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                } else if folderCount > 0 {
                    Text("\(folderCount) existing \(folderWord(folderCount)) ready to organize into your main Downloads folders.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("\(census.sortableCount) of \(census.totalFoundCount) \(fileWord(census.totalFoundCount)) ready to sort. Click a folder name to rename, or untick to keep it in Downloads.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 0) {
                        ForEach(Array($drafts.enumerated()), id: \.element.id) { index, $draft in
                            if index > 0 {
                                Rectangle().fill(palette.hairline).frame(height: 1)
                            }
                            proposalRow($draft)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))

                    HStack(alignment: .firstTextBaseline) {
                        Button("+ Add folder") {
                            let name = "New folder"
                            drafts.append(ProposalDraft(
                                id: "added-" + UUID().uuidString, name: name, originalName: name,
                                count: 0, examples: [], isAdded: true
                            ))
                        }
                        .buttonStyle(OnbLinkButtonStyle(palette: palette))
                        Spacer(minLength: 8)
                        if let census {
                            Text(proposalSummary(census))
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.muted)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    if let fp = onboardingFolderPlan, !fp.actionableItems.isEmpty {
                        let actionable = fp.actionableItems
                        let protectedCount = fp.items.filter(\.isActionLocked).count + fp.skipped.count
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("Also tidy \(actionable.count) existing \(folderWord(actionable.count)) & subfolders", isOn: $includeExistingFolders)
                                .toggleStyle(AmberCheckboxToggleStyle(palette: palette, showLabel: true))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.primary)
                            Text("Coherent folders move intact inside their matching folder; dump folders can have contents sorted later in Preview Tidy.\(protectedCount > 0 ? " \(protectedCount) protected/system \(folderWord(protectedCount)) stay untouched." : "")")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            let previewItems = Array(actionable.prefix(4))
                            if includeExistingFolders && !previewItems.isEmpty {
                                Text(previewItems.map { "\($0.folderName) → \($0.suggestedDestinationFolder)" }.joined(separator: " · ") + (actionable.count > previewItems.count ? " · +\(actionable.count - previewItems.count) more" : ""))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
                    }

                    if let census, census.isTruncated {
                        Text("Showing the first 20,000 files.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.muted)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
    }

    private func proposalRow(_ draft: Binding<ProposalDraft>) -> some View {
        let value = draft.wrappedValue
        return HStack(alignment: .top, spacing: 9) {
            Toggle("Include \(value.name)", isOn: draft.selected)
                .labelsHidden()
                .toggleStyle(AmberCheckboxToggleStyle(palette: palette, showLabel: false))
                .accessibilityLabel("Include \(value.name)")
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    TextField("Folder name", text: draft.name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(value.selected ? palette.primary : palette.muted)
                        .disabled(!value.selected)
                        .accessibilityLabel("Folder name")
                    Spacer(minLength: 6)
                    if !value.isAdded {
                        Text("\(value.count) \(fileWord(value.count))" + (value.isExisting ? " · existing" : ""))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(palette.muted)
                            .fixedSize()
                    }
                }
                if value.isOthers {
                    Text("Everything else. Rename or turn off.")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.muted)
                } else if !value.examples.isEmpty {
                    Text(value.examples.joined(separator: ", "))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func proposalSummary(_ census: FirstRunCensus) -> String {
        var parts: [String] = []
        if census.stayedCount > 0 {
            let verb = census.stayedCount == 1 ? "stays" : "stay"
            parts.append("\(census.stayedCount) \(fileWord(census.stayedCount)) \(verb) (hidden, unfinished, or still being written)")
        }
        if let fp = onboardingFolderPlan, !fp.actionableItems.isEmpty {
            if !includeExistingFolders {
                parts.append("\(fp.actionableItems.count) existing \(folderWord(fp.actionableItems.count)) untouched")
            }
        } else if census.existingFolderCount > 0 {
            parts.append("\(census.existingFolderCount) existing \(census.existingFolderCount == 1 ? "folder" : "folders") untouched")
        }
        return parts.joined(separator: " · ")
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

    @ViewBuilder private var resultContent: some View {
        if let result = sortResult {
            VStack(alignment: .leading, spacing: 10) {
                let folderMoved = folderApplyResult?.movedFolders.count ?? 0
                let folderFailures = folderApplyResult?.failures.count ?? 0
                let totalFailures = result.failures.count + result.skippedGateOrChanged.count + folderFailures
                if totalFailures == 0 {
                    if folderMoved > 0 && result.moved.count > 0 {
                        Text("\(result.moved.count) \(fileWord(result.moved.count)) and \(folderMoved) \(folderWord(folderMoved)) organized. New downloads will sort automatically.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if folderMoved > 0 {
                        Text("\(folderMoved) \(folderWord(folderMoved)) organized into your main Downloads folders. New downloads will sort automatically.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("\(result.moved.count) \(fileWord(result.moved.count)) organized into \(movedFolderCounts.count) \(folderWord(movedFolderCounts.count)). New downloads will sort automatically.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.secondary)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("\(result.moved.count + folderMoved) sorted. \(totalFailures) couldn’t be moved.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.secondary)
                    Text("New downloads will sort automatically.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.muted)
                }

                if !movedFolderCounts.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(movedFolderCounts.enumerated()), id: \.element.name) { index, row in
                            if index > 0 {
                                Rectangle().fill(palette.hairline).frame(height: 1)
                            }
                            HStack(spacing: 9) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.success)
                                Text(row.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.primary)
                                Spacer()
                                Text("\(row.count) \(fileWord(row.count))")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(palette.muted)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
                }

                if stayedDisplayCount > 0 {
                    Button("\(stayedDisplayCount) stayed in Downloads · See which") {
                        showStayedList.toggle()
                    }
                    .buttonStyle(OnbLinkButtonStyle(palette: palette))
                    if showStayedList {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                let items = stayedListItems
                                ForEach(Array(items.prefix(20).enumerated()), id: \.offset) { _, item in
                                    Text("\(item.fileName) — \(item.reason)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.secondary)
                                }
                                if items.count > 20 {
                                    Text("…and \(items.count - 20) more")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.muted)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
        }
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

    // MARK: - Step 4: Connect your browser

    private var browserPageContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageTitle("Connect your browser")
            Text("Intercept supported downloads with a Save As popup before they start.")
                .font(.system(size: 13))
                .foregroundStyle(palette.secondary)
                .padding(.top, 4)
            if organizer.isIsolated {
                Label("Browser connections are off in this trial.", systemImage: "lock")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.secondary)
                    .padding(.top, 18)
            } else {
                BrowserSetupView(authStore: authStore, variant: .onboarding) { connected = $0 }
                    .padding(.top, 16)
                Text(connected ? "Try a download after setup and look for the file in Holen." :
                     "You can also connect later in Settings.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.muted)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 34)
    }

    // MARK: - Step 5: Dock Spotlight finale + torrent options

    private var finishingPage: some View {
        VStack(spacing: 0) {
            DockSpotlightStage(palette: palette, scheme: scheme)
                .frame(height: 244)
                .clipped()

            VStack(spacing: 12) {
                Text("Finish setup")
                    .font(Theme.headingFont(size: 24))
                    .foregroundStyle(palette.primary)
                    .accessibilityAddTraits(.isHeader)

                finaleOptions

                if let error {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(hex: "F87171"))
                        .padding(.top, 4)
                }

            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            Spacer(minLength: 8)
            Rectangle().fill(palette.hairline).frame(height: 1)
            HStack(spacing: 10) {
                ProgressDots(current: 5, total: Step.allCases.count, palette: palette)
                Spacer(minLength: 8)
                Button("Back") { goBack() }
                    .buttonStyle(OnbSecondaryButtonStyle(palette: palette))
                if working {
                    ProgressView().controlSize(.small).accessibilityLabel("Working")
                }
                Button("Open Holen") { finishOnboarding() }
                    .buttonStyle(OnbPrimaryButtonStyle(palette: palette))
                    .keyboardShortcut(.defaultAction)
                    .disabled(working)
            }
            .padding(.horizontal, 24)
            .frame(height: 58)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { refreshTorrentDefaults() }
        .task { await torrentManager.refreshHelperAvailability() }
    }

    private var finaleOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if organizer.canOfferDockSetup {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Show Holen in the Dock", isOn: $configureDock)
                        .toggleStyle(AmberCheckboxToggleStyle(palette: palette))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.primary)
                    Text("Replace the Downloads stack with quick access to recently sorted files.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondary)
                }
                Divider()
            }
            torrentFinaleRow
        }
        .frame(maxWidth: 470, alignment: .leading)
    }

    @ViewBuilder private var torrentFinaleRow: some View {
        if !torrentManager.isHelperAvailable {
            Text("Torrents aren’t available in this copy of Holen, so this can be skipped.")
                .font(.system(size: 11))
                .foregroundStyle(palette.muted)
        } else if torrentBothDefault {
            HStack(spacing: 5) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                Text("Holen is your default torrent app.")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(palette.success)
        } else {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Make Holen the default torrent app")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.primary)
                    Text("Open magnet links and .torrent files in Holen. Torrents start paused.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondary)
                }
                Spacer(minLength: 8)
                Button(torrentSetting ? "Setting…" : "Set as Default") { makeDefaultTorrentApp() }
                    .buttonStyle(OnbLinkButtonStyle(palette: palette))
                    .disabled(torrentSetting || organizer.isIsolated)
                    .accessibilityLabel("Set Holen as the default torrent app")
                    .help("Set Holen as the default torrent app. Magnet links: \(handlerText(torrentMagnetInfo)); .torrent files: \(handlerText(torrentFileInfo)).")
            }
            .frame(maxWidth: 470)
            if torrentFailed {
                Text("macOS wouldn't let Holen change this. Move Holen to your Applications folder, then try again.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.muted)
            }
        }
    }

    private func handlerText(_ info: TorrentDefaultHandler.HandlerInfo) -> String {
        TorrentDefaultHandler.handlerLabel(info, ownBundleID: TorrentDefaultHandler.ownBundleID)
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
        censusProgress = nil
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
            let found = try await organizer.planner.firstRunCensus(in: manager.downloadDirectory) { checked, total in
                Task { @MainActor in
                    guard sortPhase == .scanning, checked >= (censusProgress?.checked ?? 0) else { return }
                    censusProgress = (checked, total)
                }
            }
            census = found
            drafts = found.proposals.map {
                ProposalDraft(
                    id: $0.id, name: $0.name, originalName: $0.name,
                    count: $0.count, examples: $0.examples,
                    isOthers: $0.isOthers, isExisting: $0.isExistingFolder,
                    classifierDestinations: $0.classifierDestinations
                )
            }
            let allowedForFolders = await organizer.allowedFolders(in: manager.downloadDirectory)
            let detectedFolders = FolderTidyPlanner.plan(in: manager.downloadDirectory, allowedFolders: allowedForFolders)
            onboardingFolderPlan = detectedFolders
            includeExistingFolders = !detectedFolders.actionableItems.isEmpty
            folderApplyResult = nil
            sortResult = nil
            sortPlan = nil
            batchID = nil
            showStayedList = false
            if found.totalFoundCount == 0 && detectedFolders.actionableItems.isEmpty {
                sortPhase = .empty
            } else {
                sortPhase = .proposal
            }
        } catch {
            sortPhase = .noAccess
        }
    }

    private func performInitialSort() {
        guard !preparingSort, let census else { return }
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
                // Overflow categories (more named folders than the census
                // proposal cap) were counted into Others at census time.
                // Map their classifier destinations to the chosen Others
                // folder so they tidy there when Others is ticked and stay
                // put when it is not.
                for destination in draft.classifierDestinations {
                    mappings[destination] = chosen
                }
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

        sortPhase = .proposal
        preparingSort = true
        sortCompleted = 0
        sortTotal = max(census.totalFoundCount, 1)
        justMoved = nil
        latestMovedFileName = ""
        showStayedList = false
        showAllTidyToast = false
        bucketNames = Array(names.filter { !$0.isEmpty }.prefix(7))
        bucketCounts = [:]
        pendingDropJobs = []
        activeDrops = []
        pulseFolder = nil
        dropPumpRunning = false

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
                preparingSort = false
                sortPhase = .sorting
                sortTotal = plan.includedItems.count
                sortCompleted = 0
                latestMovedFileName = ""
                let result = await organizer.planner.apply(
                    plan,
                    approvedExistingFolders: Set(tickedExisting.map { manager.downloadDirectory.appendingPathComponent($0) }),
                    markFirstPreviewComplete: false,
                    onProgress: { completed, total, just in
                        Task { @MainActor in
                            sortCompleted = completed
                            sortTotal = total
                            if let just { handleConfirmedMove(just) }
                        }
                    }
                )

                // Let the last confirmed cards land (capped so a large folder never stalls the result).
                let deadline = Date().addingTimeInterval(2.8)
                while (dropPumpRunning || !activeDrops.isEmpty || !pendingDropJobs.isEmpty) && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if !pendingDropJobs.isEmpty || !activeDrops.isEmpty {
                    for job in pendingDropJobs { bucketCounts[job.folder, default: 0] += 1 }
                    for drop in activeDrops { bucketCounts[drop.folder, default: 0] += 1 }
                    pendingDropJobs.removeAll()
                    activeDrops.removeAll()
                    pulseFolder = nil
                    dropPumpRunning = false
                }

                var appliedFolders: FolderTidyApplyResult?
                if includeExistingFolders, let currentFolderPlan = onboardingFolderPlan, !currentFolderPlan.actionableItems.isEmpty {
                    let existingTargets = currentFolderPlan.existingDestinationDirectories()
                    let proposalApproved = Set(tickedExisting.map { $0.lowercased() })
                    for dest in existingTargets {
                        let nameLower = dest.lastPathComponent.lowercased()
                        if proposalApproved.contains(nameLower) || tickedNames.contains(nameLower) || SidebarFolders.category(forFolderName: dest.lastPathComponent) != nil {
                            _ = await organizer.mover.approveExistingFolder(dest)
                        }
                    }
                    appliedFolders = await FolderTidyPlanner.apply(
                        plan: currentFolderPlan,
                        mover: organizer.mover,
                        journal: organizer.journal,
                        batchID: result.batchID
                    )
                }

                folderApplyResult = appliedFolders
                batchID = result.batchID
                sortResult = result
                sortPlan = plan
                let union = census.totalFoundCount - result.moved.count
                stayedDisplayCount = max(0, union)
                await organizer.seedRecentDownloads(urls: result.moved.map(\.destinationURL))
                organizer.folderRevision += 1
                skipSorting = false
                let movedTotal = result.moved.count + (appliedFolders?.totalMoved ?? 0)
                let intendedTotal = plan.includedItems.count + (includeExistingFolders ? (onboardingFolderPlan?.actionableItems.count ?? 0) : 0)
                let succeeded = !(movedTotal == 0 && intendedTotal > 0)
                sortPhase = succeeded ? .result : .failed
                if succeeded {
                    presentAllTidyToast(result)
                }
            } catch {
                preparingSort = false
                pendingDropJobs = []
                activeDrops = []
                pulseFolder = nil
                dropPumpRunning = false
                sortPhase = .failed
                self.error = "Holen couldn’t sort those files. Check the names or scan again if a folder changed."
            }
        }
    }

    private func presentAllTidyToast(_ result: SweepApplyResult) {
        guard result.moved.count > 0, result.failures.isEmpty, result.skippedGateOrChanged.isEmpty else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { showAllTidyToast = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2400))
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) { showAllTidyToast = false }
        }
    }

    private func handleConfirmedMove(_ text: String) {
        justMoved = text
        let parts = text.components(separatedBy: " \u{2192} ")
        guard parts.count == 2 else { return }
        let fileName = parts[0]
        let folder = parts[1]
        latestMovedFileName = fileName
        guard let index = bucketNames.firstIndex(of: folder) else { return }

        if reduceMotion {
            withAnimation(nil) { bucketCounts[folder, default: 0] += 1 }
            pulseFolder = folder
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(240))
                if pulseFolder == folder { pulseFolder = nil }
            }
            return
        }

        // Rolling cap, not a lifetime cap: while the pump has room, show a
        // fresh flying card; beyond that, count the move immediately. The
        // old lifetime cap (first 12 moves only) looked broken on large
        // sorts — cards stopped entirely while folder counts kept rising.
        if activeDrops.count + pendingDropJobs.count < 4 {
            pendingDropJobs.append(DropJob(fileName: fileName, folder: folder, bucketIndex: index))
            if !dropPumpRunning {
                dropPumpRunning = true
                Task { @MainActor in await runDropPump() }
            }
        } else {
            bucketCounts[folder, default: 0] += 1
        }
    }

    @MainActor
    private func runDropPump() async {
        while !pendingDropJobs.isEmpty || !activeDrops.isEmpty {
            if activeDrops.count < 2, !pendingDropJobs.isEmpty {
                let job = pendingDropJobs.removeFirst()
                let drop = ActiveDrop(fileName: job.fileName, folder: job.folder, bucketIndex: job.bucketIndex)
                activeDrops.append(drop)
                let dropID = drop.id
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(20))
                    if let index = activeDrops.firstIndex(where: { $0.id == dropID }) {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                            activeDrops[index].flying = true
                        }
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(390))
                    if activeDrops.contains(where: { $0.id == dropID }) {
                        withAnimation(.easeOut(duration: 0.16)) {
                            activeDrops.removeAll { $0.id == dropID }
                            bucketCounts[job.folder, default: 0] += 1
                        }
                        pulseFolder = job.folder
                        let folder = job.folder
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(230))
                            if pulseFolder == folder {
                                withAnimation(.easeOut(duration: 0.2)) { pulseFolder = nil }
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(170))
            } else {
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        dropPumpRunning = false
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

// MARK: - Palette and shared controls

private struct OnbPalette {
    let scheme: ColorScheme

    var bg: Color { scheme == .dark ? Color(hex: "1A1A1C") : .white }
    var surface: Color { scheme == .dark ? Color(hex: "262626") : Color(hex: "F6F6F6") }
    var hairline: Color { scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08) }
    var primary: Color { scheme == .dark ? Color(hex: "EAEAEA") : Color(hex: "1D1D1F") }
    var secondary: Color { scheme == .dark ? Color(hex: "A0A0A0") : Color(hex: "5A5A5E") }
    var muted: Color { scheme == .dark ? Color(hex: "757575") : Color(hex: "86868B") }
    var amber: Color { scheme == .dark ? Color(hex: "F59E0B") : Color(hex: "B45309") }
    var amberText: Color { scheme == .dark ? Color(hex: "18130B") : .white }
    var success: Color { scheme == .dark ? Color(hex: "30D158") : Color(hex: "1F883D") }
}

private struct ProgressDots: View {
    let current: Int
    let total: Int
    let palette: OnbPalette

    var body: some View {
        HStack(spacing: 6) {
            ForEach(1...total, id: \.self) { index in
                Capsule()
                    .fill(index == current ? palette.amber : Color.primary.opacity(index < current ? 0.30 : 0.16))
                    .frame(width: index == current ? 20 : 6, height: 6)
            }
            Text("\(current) of \(total)")
                .font(.system(size: 11))
                .foregroundStyle(palette.muted)
                .padding(.leading, 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current) of \(total)")
    }
}

private struct OnbPrimaryButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(palette.amberText)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 9).fill(palette.amber))
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
    }
}

private struct OnbSecondaryButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(palette.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.hairline, lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

private struct OnbPillPrimaryButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(palette.amberText)
            .padding(.horizontal, 26)
            .frame(height: 38)
            .background(Capsule().fill(palette.amber))
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
    }
}

private struct OnbPillSecondaryButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(palette.primary)
            .padding(.horizontal, 20)
            .frame(height: 38)
            .background(Capsule().fill(palette.surface))
            .overlay(Capsule().stroke(palette.hairline, lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

private struct OnbSmallButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(palette.scheme == .dark ? 0.10 : 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.hairline, lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
    }
}

private struct OnbQuietButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, 6)
            .frame(height: 36)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
    }
}

private struct OnbLinkButtonStyle: ButtonStyle {
    let palette: OnbPalette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.amber)
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
    }
}

private struct AmberCheckboxToggleStyle: ToggleStyle {
    let palette: OnbPalette
    var showLabel: Bool = true
    let size: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(configuration.isOn ? palette.amber : Color.clear)
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(configuration.isOn ? palette.amber : palette.muted.opacity(0.55), lineWidth: 1.3)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(palette.amberText)
                    }
                }
                .frame(width: size, height: size)
                if showLabel {
                    configuration.label
                }
            }
        }
        .buttonStyle(.plain)
    }
}

private struct OnbAppIcon: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: "D97706"), Color(hex: "B45309")], startPoint: .top, endPoint: .bottom))
            HolenMarkShape()
                .fill(.white)
                .frame(width: size * 0.52, height: size * 0.52)
        }
        .frame(width: size, height: size)
        .shadow(color: Color(hex: "D97706").opacity(0.35), radius: 12, y: 6)
        .accessibilityHidden(true)
    }
}

// MARK: - Sorting stage

private struct SortingStageView: View {
    let completed: Int
    let total: Int
    let currentFile: String
    let buckets: [String]
    let counts: [String: Int]
    let activeDrops: [OnboardingView.ActiveDrop]
    let pulseFolder: String?
    let palette: OnbPalette
    let reduceMotion: Bool

    private var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    private var percent: Int { Int((fraction * 100).rounded()) }

    private var headerText: String {
        let file = currentFile.isEmpty ? "Starting…" : currentFile
        if total > 0 {
            return "\(completed) of \(total) — \(file)"
        }
        return "Sorting…"
    }

    var body: some View {
        GeometryReader { geo in
            let count = buckets.count
            let spacing: CGFloat = 12
            let itemWidth: CGFloat = 68
            let totalWidth = CGFloat(count) * itemWidth + CGFloat(max(count - 1, 0)) * spacing
            let startX = (geo.size.width - totalWidth) / 2
            let rowCenterY = geo.size.height - 42

            ZStack(alignment: .topLeading) {
                // Header card
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(headerText)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text("\(percent)%")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.primary)
                    }
                    GeometryReader { bar in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(palette.amber)
                                .frame(width: max(0, bar.size.width * fraction))
                        }
                    }
                    .frame(height: 6)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))

                // Destination buckets
                if count > 0 {
                    HStack(alignment: .top, spacing: spacing) {
                        ForEach(Array(buckets.enumerated()), id: \.offset) { index, name in
                            bucketTile(name: name, index: index)
                                .frame(width: itemWidth)
                        }
                    }
                    .frame(width: max(totalWidth, 0))
                    .position(x: geo.size.width / 2, y: rowCenterY)
                }

                // Confirmed-move cards in flight
                ForEach(activeDrops) { drop in
                    if drop.bucketIndex < count {
                        let targetX = startX + CGFloat(drop.bucketIndex) * (itemWidth + spacing) + itemWidth / 2
                        let targetY = geo.size.height - 51
                        DropCardView(fileName: drop.fileName, palette: palette)
                            .rotationEffect(.degrees(drop.flying ? 7 : -6))
                            .scaleEffect(drop.flying ? 0.72 : 0.95)
                            .opacity(drop.flying ? 0.45 : 1)
                            .position(drop.flying
                                      ? CGPoint(x: targetX, y: targetY)
                                      : CGPoint(x: geo.size.width / 2, y: 100))
                    }
                }
            }
        }
    }

    private func bucketTile(name: String, index: Int) -> some View {
        let pulse = pulseFolder == name
        let count = counts[name, default: 0]
        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14).fill(palette.surface)
                    RoundedRectangle(cornerRadius: 14).fill(palette.amber.opacity(pulse ? 0.12 : 0))
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(pulse ? palette.amber.opacity(0.8) : palette.hairline, lineWidth: pulse ? 1.5 : 1)
                    Image(systemName: symbol(for: name))
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.primary.opacity(0.85))
                }
                .frame(width: 52, height: 52)
                .scaleEffect(pulse && !reduceMotion ? 1.07 : 1)
                .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72), value: pulse)

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(palette.amberText)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(palette.amber))
                        .overlay(Capsule().stroke(palette.bg, lineWidth: 1.5))
                        .offset(x: 7, y: -6)
                }
            }
            Text(name)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .frame(maxWidth: 68)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(count) \(count == 1 ? "file" : "files")")
    }

    private func symbol(for name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("doc") || lower.contains("invoice") { return "doc.text" }
        if lower.contains("install") { return "shippingbox" }
        if lower.contains("image") || lower.contains("photo") || lower.contains("picture") { return "photo" }
        if lower.contains("archive") || lower.contains("zip") { return "archivebox" }
        if lower.contains("code") || lower.contains("dev") { return "chevron.left.forwardslash.chevron.right" }
        if lower.contains("video") || lower.contains("movie") { return "film" }
        if lower.contains("music") || lower.contains("audio") { return "music.note" }
        return "folder"
    }
}

private struct DropCardView: View {
    let fileName: String
    let palette: OnbPalette

    private var badgeText: String {
        let ext = (fileName as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "FILE" : String(ext.prefix(4))
    }

    private var badgeColor: Color {
        switch badgeText {
        case "PDF": Color(hex: "DC2626")
        case "PNG", "JPG", "JPEG", "GIF", "WEBP", "HEIC": Color(hex: "2563EB")
        case "DMG", "ZIP", "PKG": Color(hex: "475569")
        default: palette.amber
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1).fill(Color(hex: "C7C7CC")).frame(width: 22, height: 2.5)
            RoundedRectangle(cornerRadius: 1).fill(Color(hex: "C7C7CC")).frame(width: 14, height: 2.5)
            Spacer(minLength: 0)
            Text(badgeText)
                .font(.system(size: 7.5, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 2.5).fill(badgeColor))
        }
        .padding(6)
        .frame(width: 46, height: 54)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: "F5F5F7")))
        .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
        .accessibilityHidden(true)
    }
}

// MARK: - Dock Spotlight finale stage

private struct DockSpotlightStage: View {
    let palette: OnbPalette
    let scheme: ColorScheme

    @State private var gridShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                dockWallpaper
                    .frame(width: geo.size.width, height: geo.size.height)

                macDock
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 20)

                // Smooth blend into the copy area
                LinearGradient(
                    stops: [
                        .init(color: palette.bg.opacity(0), location: 0),
                        .init(color: palette.bg.opacity(0.35), location: 0.55),
                        .init(color: palette.bg, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 16)
                .frame(maxWidth: .infinity)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            }
        }
        .overlayPreferenceValue(DockFolderBounds.self) { anchor in
            GeometryReader { geo in
                if let anchor {
                    let tile = geo[anchor]
                    // Match the reference's off-center pointer while using the
                    // actual tile position, even when fewer browsers are installed.
                    let pointerOffset: CGFloat = 42
                    // The folder artwork starts a few points inside its frame.
                    let pointerGap: CGFloat = 4
                    gridCard(pointerOffset: pointerOffset)
                        .padding(.bottom, geo.size.height - tile.minY + pointerGap)
                        .frame(height: geo.size.height, alignment: .bottom)
                        .position(x: tile.midX - pointerOffset, y: geo.size.height / 2)
                        .opacity(gridShown ? 1 : 0)
                }
            }
            .allowsHitTesting(false)
        }
        .task {
            if reduceMotion {
                gridShown = true
            } else {
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    withAnimation(.easeOut(duration: 0.22)) { gridShown = true }
                } catch { }
            }
        }
        .accessibilityHidden(true)
    }

    private var dockWallpaper: some View {
        ZStack(alignment: .topLeading) {
            // Dusk wallpaper
            LinearGradient(
                stops: [
                    .init(color: Color(hex: "0D1119"), location: 0),
                    .init(color: Color(hex: "161820"), location: 0.55),
                    .init(color: Color(hex: "1E1916"), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            RadialGradient(colors: [Color(hex: "F59E0B").opacity(0.16), .clear], center: .center, startRadius: 0, endRadius: 170)
                .frame(width: 320, height: 260)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .offset(x: 40, y: 30)
            RadialGradient(colors: [Color(hex: "38BDF8").opacity(0.08), .clear], center: .center, startRadius: 0, endRadius: 220)
                .frame(width: 400, height: 300)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .offset(x: -80, y: -90)

            // Mountain silhouette
            Canvas { context, size in
                var far = Path()
                far.move(to: CGPoint(x: 0, y: size.height))
                far.addLine(to: CGPoint(x: 0, y: size.height * 0.58))
                far.addQuadCurve(to: CGPoint(x: size.width * 0.52, y: size.height * 0.66), control: CGPoint(x: size.width * 0.28, y: size.height * 0.30))
                far.addQuadCurve(to: CGPoint(x: size.width, y: size.height * 0.54), control: CGPoint(x: size.width * 0.82, y: size.height * 0.48))
                far.addLine(to: CGPoint(x: size.width, y: size.height))
                far.closeSubpath()
                context.fill(far, with: .color(Color(hex: "0B0D12").opacity(0.62)))

                var near = Path()
                near.move(to: CGPoint(x: 0, y: size.height))
                near.addLine(to: CGPoint(x: 0, y: size.height * 0.78))
                near.addQuadCurve(to: CGPoint(x: size.width * 0.70, y: size.height * 0.76), control: CGPoint(x: size.width * 0.35, y: size.height * 0.52))
                near.addQuadCurve(to: CGPoint(x: size.width, y: size.height * 0.72), control: CGPoint(x: size.width * 0.88, y: size.height * 0.62))
                near.addLine(to: CGPoint(x: size.width, y: size.height))
                near.closeSubpath()
                context.fill(near, with: .color(Color(hex: "07080B").opacity(0.72)))
            }
            .allowsHitTesting(false)

        }
    }

    private func gridCard(pointerOffset: CGFloat) -> some View {
        let outline = DockGridOutline(pointerOffset: pointerOffset)

        return HStack(spacing: 8) {
            gridFile("Invoice…26.pdf", type: .pdf)
            gridFile("mockup-v2.png", type: .png)
            gridFile("Holen-1.0.dmg", type: UTType("com.apple.disk-image") ?? .data)
        }
        .foregroundStyle(Color(hex: "E5E5EA"))
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .padding(.bottom, DockGridOutline.pointerHeight)
        .background(outline.fill(Color(hex: "22242A").opacity(0.96)))
        .overlay(outline.stroke(.white.opacity(0.16), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 8)
    }

    private func gridFile(_ name: String, type: UTType) -> some View {
        VStack(spacing: 3) {
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 32, height: 32)
            Text(name)
                .font(.system(size: 9.5))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(width: 74)
    }

    private var macDock: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Self.dockAppURLs, id: \.self) { appURL in
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 32, height: 32)
            }
            dockSeparator
            Image(nsImage: NSWorkspace.shared.icon(forFile: "/Applications"))
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 32, height: 32)
            HolenFolderTile()
                .scaleEffect(0.92)
                .offset(y: -5)
                .anchorPreference(key: DockFolderBounds.self, value: .bounds) { $0 }
            dockSeparator
            Image(nsImage: Self.dockTrashIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 34, height: 34)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.22), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 7)
        .accessibilityHidden(true)
    }

    private var dockSeparator: some View {
        Rectangle()
            .fill(Color.white.opacity(0.25))
            .frame(width: 1, height: 26)
            .padding(.bottom, 6)
            .accessibilityHidden(true)
    }

    private static let dockTrashIcon: NSImage = {
        let resources = "/System/Library/CoreServices/Dock.app/Contents/Resources/"
        let candidates = [
            "s-trashfull@2x.png", "s-trashempty@2x.png",
            "s-trashfull.png", "s-trashempty.png",
            "trashfull@2x.png", "trashempty@2x.png",
            "trashfull.png", "trashempty.png",
        ]
        for candidate in candidates {
            if let image = NSImage(contentsOfFile: resources + candidate) {
                return image
            }
        }
        let trashPath = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first?.path
        let workspace = NSWorkspace.shared
        return trashPath.map { workspace.icon(forFile: $0) } ?? workspace.icon(for: .folder)
    }()

    private static let dockAppURLs: [URL] = {
        let workspace = NSWorkspace.shared
        let leadingApps = ["com.apple.finder", "md.obsidian"].compactMap {
            workspace.urlForApplication(withBundleIdentifier: $0)
        }
        let browsers = BrowserCatalog.discoverInstalledBrowsers().prefix(2).map(\.appURL)
        return leadingApps + browsers
    }()
}

private struct DockFolderBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct DockGridOutline: Shape {
    static let pointerHeight: CGFloat = 9

    let pointerOffset: CGFloat

    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 16
        let bottom = rect.maxY - Self.pointerHeight
        let tip = rect.midX + pointerOffset
        return Path { path in
            path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.maxX, y: bottom), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: bottom),
                        tangent2End: CGPoint(x: tip + 15, y: bottom), radius: radius)
            path.addLine(to: CGPoint(x: tip + 15, y: bottom))
            path.addCurve(to: CGPoint(x: tip, y: rect.maxY),
                          control1: CGPoint(x: tip + 8, y: bottom),
                          control2: CGPoint(x: tip + 5, y: rect.maxY))
            path.addCurve(to: CGPoint(x: tip - 15, y: bottom),
                          control1: CGPoint(x: tip - 5, y: rect.maxY),
                          control2: CGPoint(x: tip - 8, y: bottom))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: bottom),
                        tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.minX + radius, y: rect.minY), radius: radius)
            path.closeSubpath()
        }
    }
}

private struct HolenFolderTile: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(hex: "F59E0B"))
                .frame(width: 15, height: 12)
                .offset(x: 2, y: 3)
            RoundedRectangle(cornerRadius: 5)
                .fill(LinearGradient(colors: [Color(hex: "F59E0B"), Color(hex: "D97706")], startPoint: .top, endPoint: .bottom))
                .frame(width: 29, height: 22)
                .offset(x: 1.5, y: 9)
            HolenMarkShape()
                .fill(.white)
                .frame(width: 13, height: 13)
                .offset(x: 9.5, y: 13)
        }
        .frame(width: 32, height: 32)
    }
}

// MARK: - Window sizing for the 620 × 520 setup window

struct WindowModeSizer: NSViewRepresentable {
    let onboarding: Bool

    final class HostingView: NSView {
        var onboarding = true
        var lastMode: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func update(onboarding: Bool) {
            self.onboarding = onboarding
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let window else { return }
            if onboarding {
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.styleMask.remove(.resizable)
                window.minSize = NSSize(width: 620, height: 520)
                window.maxSize = NSSize(width: 620, height: 520)
                let current = window.frame.size
                if lastMode != true || abs(current.width - 620) > 1 || abs(current.height - 520) > 1 {
                    let screen = window.screen ?? NSScreen.main
                    var frame = window.frame
                    frame.size = NSSize(width: 620, height: 520)
                    if let visible = screen?.visibleFrame {
                        frame.origin.x = visible.midX - frame.width / 2
                        frame.origin.y = visible.midY - frame.height / 2
                    }
                    window.setFrame(frame, display: true)
                }
            } else {
                window.styleMask.insert(.resizable)
                window.styleMask.insert(.fullSizeContentView)
                window.minSize = NSSize(width: Theme.Metrics.minWindowWidth, height: Theme.Metrics.minWindowHeight)
                window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                if lastMode == true {
                    let screen = window.screen ?? NSScreen.main
                    var frame = window.frame
                    frame.size = NSSize(width: 1180, height: 680)
                    if let visible = screen?.visibleFrame {
                        frame.origin.x = visible.midX - frame.width / 2
                        frame.origin.y = visible.midY - frame.height / 2
                    }
                    window.setFrame(frame, display: true)
                }
            }
            lastMode = onboarding
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var mode: Bool?
    }

    func makeNSView(context: Context) -> HostingView {
        let view = HostingView()
        view.onboarding = onboarding
        context.coordinator.mode = onboarding
        return view
    }

    func updateNSView(_ nsView: HostingView, context: Context) {
        nsView.update(onboarding: onboarding)
    }
}
