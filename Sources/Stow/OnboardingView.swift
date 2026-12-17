import AppKit
import ApplicationServices
import MDMCore
import StowAppSupport
import StowOrganizer
import SwiftUI
import UserNotifications

struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case access, permissions, categories, browser, torrents

        var heading: String {
            switch self {
            case .access: "Welcome to Holen"
            case .permissions: "Permissions"
            case .categories: "Pick your folders"
            case .browser: "Connect your browser"
            case .torrents: "Torrents"
            }
        }
    }

    struct CategoryDraft: Identifiable {
        let id: String
        var name: String
        var selected = true
    }

    let authStore: BridgeAuthStore
    let close: (Bool) -> Void

    @Environment(DownloadManager.self) private var manager
    @Environment(OrganizerModel.self) private var organizer
    @Environment(\.colorScheme) private var scheme
    @AppStorage(OrganizerModel.onboardingKey) private var completed = false
    @AppStorage(OrganizerModel.watchDesktopKey) private var watchDesktopPreference = false
    @AppStorage(OrganizerModel.aiSortingKey) private var aiEnabledPreference = true

    @State private var step: Step = .access
    @State private var working = false
    @State private var error: String?
    @State private var watchDesktop = false
    @State private var configureDock = false
    @State private var aiEnabled = true
    @State private var review: CategoryReview?
    @State private var categories: [CategoryDraft] = []
    @State private var tidy = false
    @AppStorage("skippedSortingSetup") private var skipped = false
    @State private var connected = false
    @State private var skipSorting = false
    @State private var downloadsAccessGranted = false
    @State private var accessibilityTrusted = false
    @State private var torrentMagnetIsDefault = false
    @State private var torrentFileIsDefault = false
    @State private var notificationsBadge = "Checking…"
    @State private var notificationsAskable = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ArrivalArt(stage: step.rawValue)
                    .frame(width: proxy.size.width * 0.41)
                    .clipped()
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 6) {
                        ForEach(Step.allCases, id: \.self) { item in
                            Capsule().fill(item.rawValue <= step.rawValue ? Color.primary : .secondary.opacity(0.25))
                                .frame(width: 26, height: 4)
                        }
                        Text("\(step.rawValue + 1) of \(Step.allCases.count)").font(.callout).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(step.heading).font(Theme.headingFont(size: 32)).accessibilityAddTraits(.isHeader)
                            switch step {
                            case .access: accessStep
                            case .permissions: permissionsStep
                            case .categories: categoriesStep
                            case .browser: browserStep
                            case .torrents: torrentsStep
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
                        if step == .access {
                            Button("Skip sorting") {
                                skipSorting = true
                                error = nil
                                step = .browser
                            }
                        } else {
                            Button("Back") {
                                error = nil
                                if step == .torrents {
                                    step = .browser
                                } else if step == .browser {
                                    step = skipSorting ? .access : .categories
                                } else if step == .categories {
                                    step = .permissions
                                } else {
                                    step = .access
                                }
                            }
                        }
                        Spacer()
                        if working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                        nextAction.buttonStyle(.borderedProminent).tint(Color(hex: "254942"))
                            .keyboardShortcut(.defaultAction)
                    }.controlSize(.large).disabled(working)
                }
                .frame(maxWidth: 470, maxHeight: min(415, max(0, proxy.size.height - 80)))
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
            accessibilityTrusted = AXIsProcessTrusted()
        }
    }

    /// macOS allowances Holen needs to run at full capacity. Every row is
    /// optional: Continue and Skip for now are always enabled, so nobody is
    /// ever trapped here. Statuses refresh on appear and via Refresh;
    /// Files & Folders is re-checked by trying the same baseline read the
    /// access step uses, Accessibility uses the live AX trust check, and
    /// Full Disk Access has no public status API, so it honestly shows
    /// as optional instead of guessing.
    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Holen runs best with a few macOS permissions. Each one is optional — you can continue without any of them and add them later if a feature needs it.")
                .font(.system(size: 16)).lineSpacing(3)
            permissionRow(
                icon: "folder",
                title: "Files & Folders",
                detail: "Lets Holen read and sort your Downloads folder.",
                badge: downloadsAccessGranted ? "Allowed" : "Not set yet",
                pane: "Privacy_FilesAndFolders"
            )
            permissionRow(
                icon: "lock.shield",
                title: "Full Disk Access",
                detail: "Optional. Helps Holen find downloads in more places.",
                badge: "Optional",
                pane: "Privacy_AllFiles"
            )
            permissionRow(
                icon: "accessibility",
                title: "Accessibility",
                detail: "Lets Holen help with keyboard shortcuts and windows.",
                badge: accessibilityTrusted ? "Allowed" : "Not granted",
                pane: "Privacy_Accessibility"
            )
            permissionRow(
                icon: "bell",
                title: "Notifications",
                detail: "Tells you when a download finishes, even with the pop-ups off.",
                badge: notificationsBadge,
                pane: "Privacy_Notifications",
                actionTitle: notificationsAskable ? "Allow" : "Open Settings",
                action: notificationsAskable ? { requestNotificationPermission() } : nil
            )
            permissionRow(
                icon: "network",
                title: "Local Network",
                detail: "Optional. Torrent peers and trackers on your network need it; macOS asks automatically the first time a torrent runs.",
                badge: "Asks automatically",
                pane: "Privacy_LocalNetwork"
            )
            HStack {
                Button("Skip for now") { scanCategories() }
                Spacer()
                Button("Refresh") { refreshPermissions() }
            }
        }
        .onAppear { refreshPermissions() }
    }

    private func permissionRow(icon: String, title: String, detail: String, badge: String, pane: String,
                               actionTitle: String = "Open Settings", action: (() -> Void)? = nil) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Text(badge).font(Theme.captionFont).foregroundStyle(.secondary)
            Button(actionTitle) {
                if let action { action() } else { openSettingsPane(pane) }
            }
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            refreshPermissions()
        }
    }

    private func openSettingsPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                notificationsAskable = status == .notDetermined
                notificationsBadge = switch status {
                case .authorized, .provisional, .ephemeral: "Allowed"
                case .denied: "Not allowed"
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

    private var torrentsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Let Holen open magnet links and .torrent files from your browser and Finder. Opened torrents are added paused — nothing downloads until you press Resume in Torrents.")
                .font(.system(size: 16)).lineSpacing(3)
            Label(torrentMagnetIsDefault ? "Magnet links open in Holen" : "Magnet links: not set yet",
                  systemImage: torrentMagnetIsDefault ? "checkmark.circle.fill" : "circle")
            Label(torrentFileIsDefault ? ".torrent files open in Holen" : ".torrent files: not set yet",
                  systemImage: torrentFileIsDefault ? "checkmark.circle.fill" : "circle")
            HStack {
                Button("Make Holen my torrent app") { makeDefaultTorrentApp() }
                    .disabled((torrentMagnetIsDefault && torrentFileIsDefault) || organizer.isIsolated)
                Spacer()
                Button("Refresh") { refreshTorrentDefaults() }
            }
            if organizer.isIsolated {
                Text("This setup is skipped in the temporary test copy.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("You can change this later in Settings. Skipping is fine — .torrent files that land in Downloads are still picked up paused.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .onAppear { refreshTorrentDefaults() }
    }

    private func refreshTorrentDefaults() {
        let ownID = TorrentDefaultHandler.ownBundleID
        torrentMagnetIsDefault = !ownID.isEmpty && TorrentDefaultHandler.currentMagnetHandlerBundleID() == ownID
        torrentFileIsDefault = !ownID.isEmpty && TorrentDefaultHandler.currentTorrentHandlerBundleID() == ownID
    }

    private func makeDefaultTorrentApp() {
        working = true
        Task {
            _ = await TorrentDefaultHandler.makeDefault()
            working = false
            refreshTorrentDefaults()
        }
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Holen can sort new downloads as they arrive. Your existing files stay put until you review and approve a move.")
                .font(.system(size: 16)).lineSpacing(3)
            Label(organizer.isIsolated ? "Downloads · Temporary files" : manager.downloadDirectory.path, systemImage: "folder")
                .textSelection(.enabled)
            Divider()
            SortingChoice(enabled: $aiEnabled)
            #if !STOW_BETA
            if !organizer.isIsolated { Toggle("Also watch Desktop", isOn: $watchDesktop) }
            #endif
            if organizer.canOfferDockSetup {
                Toggle("Show Recent Downloads in the Dock", isOn: $configureDock)
            }
        }
    }

    private var categoriesStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let review {
                if categories.isEmpty {
                    Text("Holen will sort by file type until you add a folder.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(review.usedModel
                         ? "Apple Intelligence suggested these folders from file and folder names."
                         : "These suggestions come from offline rules and the types of files already here.")
                    Text("Selected folders are confirmed. Uncheck any you don’t want; you can change these later in Settings. Selected existing folders can receive new downloads.")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach($categories) { $category in
                        HStack {
                            Toggle("Use \(category.name)", isOn: $category.selected).labelsHidden()
                                .accessibilityLabel("Use \(category.name)")
                            TextField("Folder name", text: $category.name).disabled(!category.selected)
                            if review.isExistingFolder(category.name) {
                                Text("Existing").font(Theme.captionFont).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Toggle("Preview existing files after setup", isOn: $tidy)
                    Button("Scan Again", action: scanCategories).disabled(working)
                }
            } else if working {
                Text("Reading file and folder names…").foregroundStyle(.secondary)
            } else {
                Button("Scan Folders", action: scanCategories)
            }
        }
    }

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

    @ViewBuilder private var nextAction: some View {
        switch step {
        case .access:
            Button("Allow folder access", action: grantAccess)
        case .permissions:
            Button("Continue") { scanCategories() }
        case .categories:
            Button("Continue") {
                error = nil
                connected = false
                step = .browser
            }.disabled(review == nil)
        case .browser:
            Button("Continue") { step = .torrents }
        case .torrents:
            Button(connected || organizer.isIsolated ? "Open Holen" : "Finish") {
                if skipSorting { skipped = true; close(false) } else { confirmCategories() }
            }
        }
    }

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
                accessibilityTrusted = AXIsProcessTrusted()
                step = .permissions
            } catch {
                self.error = "Holen couldn’t read or save access to the folder. Check Files & Folders access in System Settings and try again."
            }
        }
    }

    private func scanCategories() {
        error = nil
        working = true
        Task {
            defer { working = false }
            await readCategories()
        }
    }

    private func readCategories() async {
        step = .categories
        review = nil
        let model = OrganizerModel.classifier(enabled: aiEnabled)
        do {
            let found = try await organizer.planner.discoverCategories(in: manager.downloadDirectory, using: model)
            categories = found.suggestions.map { CategoryDraft(id: $0, name: $0) }
            review = found
        } catch {
            self.error = "Holen couldn’t read this folder. Go back to check access, or scan again."
        }
    }

    private func confirmCategories() {
        guard let review else { return }
        let choices = Dictionary(uniqueKeysWithValues: categories.filter(\.selected).map {
            ($0.id, $0.name.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        guard CategorySuggestions.validated(Array(choices.values), limit: choices.count, allowTypeTitles: true).count == choices.count else {
            error = "Use a different, valid folder name for every selected row."
            return
        }
        error = nil
        working = true
        Task {
            defer { working = false }
            do {
                try await organizer.planner.confirmCategories(choices, from: review)
                await finish()
            } catch {
                self.error = "Holen couldn’t save those folders. Check the names or scan again if a folder changed."
            }
        }
    }

    private func finish() async {
        aiEnabledPreference = aiEnabled
        await organizer.configureAI(enabled: aiEnabled)
        watchDesktopPreference = watchDesktop
        organizer.watchDesktop = watchDesktop
        organizer.onboardingComplete = true
        // Record the watching request even if history recovery is still in
        // flight; recoverAndStart arms watching as soon as recovery finishes,
        // so finishing setup fast never silently skips watching this session.
        organizer.requestAutomaticSorting(manager: manager)
        if configureDock && organizer.canOfferDockSetup {
            do { _ = try await organizer.setDockEnabled(true) }
            catch { organizer.message = "Holen couldn’t update the Dock. Recent Downloads is available in the menu bar." }
        }
        skipped = false
        completed = true
        close(tidy)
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
                    .frame(width: min(96, w * 0.22))
                    .rotationEffect(.degrees(14)).position(x: end.x + 25, y: end.y - 20)
                HStack(spacing: 10) {
                    StowMarkShape().frame(width: 38, height: 38)
                    Text("Holen").font(Theme.wordmarkFont(size: 38))
                }.foregroundStyle(Color(hex: "163F3A")).position(x: w / 2, y: h * 0.18)
            }
        }.accessibilityHidden(true)
    }
}
