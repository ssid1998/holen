import AppKit
import HolenCore
import Observation
import HolenOrganizer

/// A main-window action requested from elsewhere (menu-bar popover, Settings)
/// before the main window has mounted. Consumed deterministically by
/// `MainView` on appear/change instead of a timed notification delay.
public enum PendingMainAction: Equatable, Sendable {
    case showTidy
    case showOnboarding
    case showTorrents
    /// Files opened in Holen (Finder Quick Action / `open -a`): front
    /// the downloads list and select the matching downloads.
    case selectDownloads(paths: [String])
}

@MainActor @Observable
public final class OrganizerModel {
    public nonisolated static let watchDesktopKey = "watchDesktopFolder"
    public nonisolated static let onboardingKey = "hasCompletedOnboarding"
    public nonisolated static let aiSortingKey = "aiSortingEnabled"

    /// The defaults suite Settings writes to (isolated suite in test
    /// mode, standard otherwise). Automation and aging preferences MUST
    /// read from here, never `UserDefaults.standard` directly.
    @ObservationIgnored public let defaults: UserDefaults
    public let planner: SweepPlanner
    public let mover: ExclusiveMover
    public let journal: UndoJournal
    public let recent: RecentDownloadsHardlinkStore
    public let dock: DockStackManager
    public var plan: SweepPlan?
    public var folderPlan: FolderTidyPlan?
    public var unapprovedFolderDestinations: [URL] = []
    /// Incremented whenever sorting or folder tidy changes files on disk,
    /// so the unified sidebar can refresh live folder counts.
    public var folderRevision = 0
    public var busy = false
    public var message: String?
    public func dismissMessage() {
        message = nil
        showRestoreAction = false
    }
    /// Set by Settings before `openWindow(id: "main")`; the
    /// latest request wins if several are made before MainView mounts.
    public var pendingMainAction: PendingMainAction?
    public func requestMainAction(_ action: PendingMainAction) {
        pendingMainAction = action
    }
    @discardableResult
    public func consumePendingMainAction() -> PendingMainAction? {
        defer { pendingMainAction = nil }
        return pendingMainAction
    }

    /// Maps opened file paths to tracked downloads: exact destination /
    /// original path first, filename fallback second (Recent-folder
    /// hardlinks and sorted copies share the file name, not the path).
    public nonisolated static func matchingDownloadIDs(paths: [String], in downloads: [Download]) -> Set<UUID> {
        let wanted = Set(paths)
        var matched = downloads.filter { wanted.contains($0.destination.path) }
        if matched.isEmpty {
            let names = Set(paths.map { URL(fileURLWithPath: $0).lastPathComponent })
            matched = downloads.filter { names.contains($0.fileName) }
        }
        return Set(matched.map(\.id))
    }

    static let openInHolenQuickActionVersionKey = "openInHolenQuickActionVersion"

    /// Installs the bundled "Open in Holen" Finder Quick Action into
    /// ~/Library/Services once per workflow version. Skipped silently
    /// when the resource is absent (dev/CLI/test bundles). Deleting
    /// the workflow manually is respected: the version stamp stays,
    /// so Holen does not reinstall it until the workflow version bumps.
    static func installOpenInHolenQuickAction(defaults: UserDefaults, version: Int = 1) {
        guard defaults.integer(forKey: openInHolenQuickActionVersionKey) < version else { return }
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource: "Open in Holen", withExtension: "workflow", subdirectory: "QuickActions"),
              fm.fileExists(atPath: source.path) else { return }
        let services = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Services", isDirectory: true)
        let destination = services.appendingPathComponent("Open in Holen.workflow", isDirectory: true)
        do {
            try fm.createDirectory(at: services, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: source, to: destination)
            defaults.set(version, forKey: openInHolenQuickActionVersionKey)
        } catch {
            // The Quick Action is a nicety; never block launch on it.
        }
    }
    public private(set) var showRestoreAction = false
    public var history: [UndoJournalEntry] = []
    public var recoveryIssues: [RecoveryIssue] = []
    public var rules: [ClassificationRule] = []
    /// Opt-in file-aging rules, persisted as JSON in standard defaults.
    public var agingRules: [CategoryAgingRule] = CategoryAgingRule.defaults
    public var watchDesktop = false
    public var onboardingComplete = false
    public var isWatching = false
    /// Fired for each file the watcher sorts automatically — downloads that
    /// bypassed Holen's capture (e.g. JS-triggered browser downloads) — so
    /// the app can announce them like Holen-managed downloads instead of
    /// sorting silently. Argument is the sorted destination URL.
    @ObservationIgnored public var onAutoSorted: ((URL) -> Void)?
    /// Fired whenever automatic watching starts or pauses, with the current
    /// watched roots (`[]` when paused), so TorrentManager can mirror the
    /// same folders for automatic `.torrent` pickup.
    @ObservationIgnored public var onWatchedRootsChanged: (([URL]) -> Void)?
    public let supportDirectory: URL
    private let rulesURL: URL
    private let testRoot: URL?
    public var isIsolated: Bool { testRoot != nil }
    public var canOfferDockSetup: Bool {
        #if HOLEN_BETA
        false
        #else
        !isIsolated
        #endif
    }
    private var automaticTask: Task<Void, Never>?
    private weak var automationManager: DownloadManager?
    private var automationAttempts: [String: Date] = [:]
    private var lastAgingSweep: Date?
    private var watcher: DirectoryWatcher?
    private var watchedRootsKey: [String] = []
    private var scanInProgress = false
    public private(set) var historyRecovered = false
    /// True once watching has been requested while onboarding is complete,
    /// even if history recovery is still in flight. Cleared only by
    /// `pauseWatching()`. This makes the first-session race deterministic:
    /// whichever of onboarding/recovery finishes second arms watching,
    /// instead of the request being silently dropped.
    public private(set) var watchingRequested = false

    /// Builds the planner configuration from the user's saved rules and the
    /// current Media preference (Video/Audio Tier 1 homes follow it).
    public static let smartRenameKey = "smartRenameEnabled"
    public static let autoExtractArchivesKey = "autoExtractArchivesEnabled"
    public static let autoExtractTrashKey = "autoExtractArchiveToTrash"
    public static let autoInstallDMGsKey = "autoInstallDMGsEnabled"
    public static let autoInstallTrashKey = "autoInstallDMGToTrash"
    public static let fileAgingEnabledKey = "fileAgingEnabled"
    public static let fileAgingRulesKey = "fileAgingRules"

    static func makeConfiguration(userRules: [ClassificationRule], defaults: UserDefaults = .standard) -> Layer1Configuration {
        var config = Layer1Configuration.default
        config.userRules = userRules
        config.mediaFoldersEnabled = MediaResolver.isEnabled(defaults: defaults)
        config.smartRenameEnabled = defaults.bool(forKey: smartRenameKey)
        return config
    }

    public var desktopDirectory: URL {
        if let testRoot {
            let desktop = testRoot.appendingPathComponent("Desktop", isDirectory: true)
            try? FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
            return desktop
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    public func watchedRoots(for manager: DownloadManager) -> [URL] {
        var roots = [manager.downloadDirectory]
        if watchDesktop {
            let desktop = desktopDirectory
            if desktop.standardizedFileURL.resolvingSymlinksInPath().path != manager.downloadDirectory.standardizedFileURL.resolvingSymlinksInPath().path {
                roots.append(desktop)
            }
        }
        return roots
    }

    /// The Recent folder lives at `Support/Holen`. Older builds used
    /// `Support/Recent Downloads`; migrate by moving the contents into
    /// a brand-new folder (not a rename): the Dock/IconServices icon
    /// cache is keyed to the folder's identity, so a renamed folder
    /// would keep showing the generic icon instead of Holen's. The
    /// Dock tile rewrite to the new path happens through the normal
    /// DockStackManager adoption path on the next enable. Same-volume
    /// moves preserve the APFS hardlinks inside.
    static func migratedRecentDirectory(support: URL) -> URL {
        let fm = FileManager.default
        let newDirectory = support.appendingPathComponent("Holen", isDirectory: true)
        let oldDirectory = support.appendingPathComponent("Recent Downloads", isDirectory: true)
        guard fm.fileExists(atPath: oldDirectory.path), !fm.fileExists(atPath: newDirectory.path) else {
            return newDirectory
        }
        var movedNames: [String] = []
        do {
            try fm.createDirectory(at: newDirectory, withIntermediateDirectories: true)
            let entries = try fm.contentsOfDirectory(at: oldDirectory, includingPropertiesForKeys: nil)
            for entry in entries where entry.lastPathComponent != ".DS_Store" {
                try fm.moveItem(at: entry, to: newDirectory.appendingPathComponent(entry.lastPathComponent))
                movedNames.append(entry.lastPathComponent)
            }
            // Point the saved index at the new folder paths.
            let indexURL = support.appendingPathComponent("recent-index.json")
            if let data = try? Data(contentsOf: indexURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if var stored = try? decoder.decode([RecentHardlinkEntry].self, from: data) {
                    let oldPrefix = oldDirectory.path + "/"
                    stored = stored.map { entry in
                        guard entry.linkPath.hasPrefix(oldPrefix) else { return entry }
                        return RecentHardlinkEntry(
                            originalPath: entry.originalPath,
                            linkPath: newDirectory.path + "/" + String(entry.linkPath.dropFirst(oldPrefix.count)),
                            fingerprint: entry.fingerprint,
                            addedAt: entry.addedAt
                        )
                    }
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try? encoder.encode(stored).write(to: indexURL, options: .atomic)
                }
            }
            return newDirectory
        } catch {
            // Roll back best-effort so a later launch retries cleanly.
            for name in movedNames {
                try? fm.moveItem(at: newDirectory.appendingPathComponent(name), to: oldDirectory.appendingPathComponent(name))
            }
            if movedNames.isEmpty { try? fm.removeItem(at: newDirectory) }
            return oldDirectory
        }
    }

    public init(support: URL, safety: SafetyGate, metadata: SourceMetadataStore, manager: DownloadManager, testRoot: URL? = nil, defaults: UserDefaults = .standard) {
        self.testRoot = testRoot
        self.supportDirectory = support
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let recentDirectory = Self.migratedRecentDirectory(support: support)
        let recent: RecentDownloadsHardlinkStore
        if let testRoot {
            let trash = testRoot.appendingPathComponent("TestTrash", isDirectory: true)
            recent = RecentDownloadsHardlinkStore(recentDirectory: recentDirectory, indexFileURL: support.appendingPathComponent("recent-index.json"), retireItem: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            })
        } else {
            recent = RecentDownloadsHardlinkStore(recentDirectory: recentDirectory, indexFileURL: support.appendingPathComponent("recent-index.json"))
        }
        let mover = ExclusiveMover(journal: journal, safetyGate: safety, recentStore: recent)
        let rulesURL = support.appendingPathComponent("rules.json")
        let rules = (try? Data(contentsOf: rulesURL)).flatMap { try? JSONDecoder().decode([ClassificationRule].self, from: $0) } ?? []
        self.defaults = defaults
        let config = Self.makeConfiguration(userRules: rules, defaults: defaults)
        self.rulesURL = rulesURL
        self.rules = rules
        if let data = defaults.data(forKey: Self.fileAgingRulesKey),
           let decoded = try? JSONDecoder().decode([CategoryAgingRule].self, from: data) {
            agingRules = decoded
        }
        let dock: DockStackManager
        if let testRoot {
            dock = DockStackManager(backend: PlistFileDockBackend(plistURL: testRoot.appendingPathComponent("test-dock.plist")), supportDirectory: support, downloadsDirectory: testRoot.appendingPathComponent("Downloads"), recentDirectory: recentDirectory, restartDock: {})
        } else {
            dock = DockStackManager(supportDirectory: support, recentDirectory: recentDirectory)
        }
        self.dock = dock
        self.journal = journal
        self.recent = recent
        self.mover = mover
        self.planner = SweepPlanner(safetyGate: safety, mover: mover, metadataStore: metadata, configuration: config, policyStateURL: support.appendingPathComponent("sort-policy.json"), onMoved: { result in
            await MainActor.run { _ = manager.syncMovedDownload(from: result.sourceURL, to: result.destinationURL) }
        })
        // Keep the file peeking behind the Holen Dock folder current:
        // every Recent-store change (download landed, sorted, removed)
        // re-stamps the folder icon with the newest file's icon. The
        // refresh itself is a no-op unless the Dock swap is active,
        // and a launch-time refresh catches up anything that changed
        // while Holen was quit.
        let dockManager = dock
        Task { await recent.setChangeHandler { Task { await dockManager.refreshFolderIcon() } } }
        Task { await dock.refreshFolderIcon() }
        // Native Dock stack is replaced by the custom menu-bar Recent
        // Downloads popover, so launch no longer re-enables/repairs it.
        if testRoot == nil {
            Self.installOpenInHolenQuickAction(defaults: defaults)
        }
    }

    public func dockEnabled() async -> Bool { await dock.currentState()?.isActive ?? false }
    /// Uninstall-grade Dock cleanup: removes Holen's Recent tile
    /// (current and legacy paths) and restores the original
    /// Downloads tile when one was saved. Used only by the
    /// uninstall flow; the Settings toggle keeps the polite
    /// `disable()` semantics.
    public func disableDockForUninstall() async throws {
        _ = try await dock.disableForUninstall()
    }

    public func setDockEnabled(_ enabled: Bool) async throws -> Bool {
        if enabled { _ = try await dock.enable(); return true }
        let result = try await dock.disable()
        if result == .leftUntouchedUserModified { message = "You changed the Downloads stack yourself, so Holen left it as you set it. Recent Downloads is still in the menu bar." }
        return false
    }

    /// First auto-sorted arrivals notice for the main window:
    /// "Sorted report.pdf \u{2192} Documents" with Undo.
    public struct AutoSortedNotice: Equatable, Sendable {
        public let entryID: UUID
        public let fileName: String
        public let folderName: String
        public init(entryID: UUID, fileName: String, folderName: String) {
            self.entryID = entryID
            self.fileName = fileName
            self.folderName = folderName
        }
    }
    public var autoSortedNotice: AutoSortedNotice?
    public func dismissAutoSortedNotice() { autoSortedNotice = nil }
    public func undoAutoSortedNotice(manager: DownloadManager) async {
        guard let notice = autoSortedNotice else { return }
        autoSortedNotice = nil
        await restoreFile(id: notice.entryID, manager: manager)
    }

    /// Reverses a whole journal batch (one onboarding "Undo sort") in
    /// one action. Returns the restored count and per-file failures;
    /// files changed since the batch are left where they are.
    @discardableResult
    public func undoBatch(batchID: UUID, manager: DownloadManager) async -> (restored: Int, failures: [(entryID: UUID, errorDescription: String)]) {
        guard historyRecovered else {
            message = "Resolve the interrupted file operation before continuing."
            return (0, [])
        }
        let outcome = await mover.restoreBatch(batchID: batchID)
        for restored in outcome.restored {
            _ = manager.syncMovedDownload(from: restored.fromURL, to: restored.restoredURL)
        }
        _ = await pruneJournal()
        await refreshHistory()
        return (outcome.restored.count, outcome.failures)
    }

    /// Seeds the Dock Recent Downloads store with the newest sorted
    /// files (the initial onboarding sort calls this right after moving).
    public func seedRecentDownloads(urls: [URL]) async {
        let base = Date()
        let items = urls.enumerated().map { (originalURL: $0.element, addedAt: base.addingTimeInterval(TimeInterval($0.offset))) }
        _ = await recent.ensureLinked(items)
    }

    /// Delete means delete: removes the downloads and moves their finished files
    /// to Trash (never a permanent unlink), then drops any Recent Downloads link
    /// to them so the file is not still reachable from the Dock recents stack.
    public func deleteDownloads(_ ids: Set<UUID>, manager: DownloadManager) {
        let destinations = manager.downloads.filter { ids.contains($0.id) }.map(\.destination)
        manager.remove(ids, deleteFiles: true)
        guard !destinations.isEmpty else { return }
        let recent = recent
        Task {
            for url in destinations {
                await recent.remove(originalURL: url)
            }
        }
    }

    public func recentEntries() async -> [RecentHardlinkEntry] { await recent.entries() }
    public func restoreRecent(_ item: RecentHardlinkEntry, manager: DownloadManager) async {
        do {
            let entries = try await journal.entries()
            guard let match = entries.last(where: { $0.status == .completed && $0.actualDestinationPath == item.originalPath }) else {
                message = "No restorable history was found for this file."
                return
            }
            await restore(match, manager: manager)
        } catch { message = "Could not load undo history: \(error.localizedDescription)" }
    }

    public func refreshHistory() async {
        do { history = try await journal.entries().sorted { $0.timestamp > $1.timestamp } }
        catch { message = "Could not load undo history: \(error.localizedDescription)" }
    }
    public func saveRule(extension fileExtension: String, folder: String) async {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n")).lowercased()
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }),
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":") else {
            message = "Enter a file extension and a single folder name."
            return
        }
        var updated = rules
        updated.append(ClassificationRule(name: ".\(ext)", destinationFolder: name, fileExtension: ext))
        do {
            try JSONEncoder().encode(updated).write(to: rulesURL, options: .atomic)
            rules = updated
            let config = Self.makeConfiguration(userRules: updated, defaults: defaults)
            await planner.setConfiguration(config)
        } catch { message = "Could not save rule: \(error.localizedDescription)" }
    }
    public func deleteRule(_ id: UUID) async {
        let updated = rules.filter { $0.id != id }
        do {
            try JSONEncoder().encode(updated).write(to: rulesURL, options: .atomic)
            rules = updated
            let config = Self.makeConfiguration(userRules: updated, defaults: defaults)
            await planner.setConfiguration(config)
        } catch { message = "Could not save rules: \(error.localizedDescription)" }
    }

    /// Inserts or replaces a custom rule (matched by id) and persists it.
    public func saveUserRule(_ rule: ClassificationRule) async {
        var updated = rules
        if let index = updated.firstIndex(where: { $0.id == rule.id }) {
            updated[index] = rule
        } else {
            updated.append(rule)
        }
        await persistRules(updated)
    }

    public func moveUserRules(fromOffsets source: IndexSet, toOffset destination: Int) async {
        // Array.move(fromOffsets:) is a SwiftUI extension; this support
        // target stays UI-free, so reorder manually with the same semantics.
        let moving = source.sorted().map { rules[$0] }
        var remaining = rules.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let removedBefore = source.filter { $0 < destination }.count
        let insertIndex = max(0, min(destination - removedBefore, remaining.count))
        remaining.insert(contentsOf: moving, at: insertIndex)
        await persistRules(remaining)
    }

    public func saveAgingRules(_ updated: [CategoryAgingRule]) {
        agingRules = updated
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: Self.fileAgingRulesKey)
        }
    }

    /// Runs the opt-in automation passes now (archive extraction, DMG
    /// install, file aging) for the currently watched roots. No-op when
    /// watching was never started or every feature is off.
    public func runAutomationSweep() async {
        guard let manager = automationManager else { return }
        runFileAgingIfDue(manager: manager, force: true)
        await runExtractInstallPass(manager: manager, movedDestinations: [])
    }

    public func refreshPlannerConfiguration() async {
        await planner.setConfiguration(Self.makeConfiguration(userRules: rules, defaults: defaults))
    }

    private func persistRules(_ updated: [ClassificationRule]) async {
        do {
            try JSONEncoder().encode(updated).write(to: rulesURL, options: .atomic)
            rules = updated
            let config = Self.makeConfiguration(userRules: updated, defaults: defaults)
            await planner.setConfiguration(config)
        } catch { message = "Could not save rules: \(error.localizedDescription)" }
    }

    public func allowedFolders(in root: URL) async -> [String] {
        await planner.allowedFolders(in: root)
    }

    /// Moves one reviewed file to the user's chosen folder; returns an
    /// error message, or nil on success. Optionally persists the starter
    /// rule drafted from that review choice.
    public func reviewedMove(_ skipped: SkippedPlanItem, root: URL, folder: String, saveAsRule: Bool) async -> String? {
        do {
            let outcome = try await planner.applyReviewedMove(sourceURL: skipped.sourceURL, rootURL: root, destinationFolder: folder)
            if saveAsRule { await saveUserRule(outcome.draftRule) }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
    public func restore(_ entry: UndoJournalEntry, manager: DownloadManager) async {
        await restoreFile(id: entry.id, manager: manager)
    }

    public func undoLast(manager: DownloadManager) async {
        await restoreFile(id: nil, manager: manager)
    }

    private func restoreFile(id: UUID?, manager: DownloadManager) async {
        showRestoreAction = false
        guard historyRecovered else { message = "Resolve the interrupted file operation before continuing."; return }
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        busy = true
        defer { busy = false }
        do {
            let target: UUID
            if let id {
                target = id
            } else {
                guard let latest = try await journal.entries().last(where: { $0.status == .completed }) else {
                    message = "No moved files to restore."
                    return
                }
                target = latest.id
            }
            let result = try await mover.restore(entryID: target)
            _ = manager.syncMovedDownload(from: result.fromURL, to: result.restoredURL)
            let pruned = await pruneJournal()
            await refreshHistory()
            message = "Restored \(result.restoredURL.lastPathComponent)."
                + (pruned ? "" : " Holen could not clean up old undo history, but the file was restored.")
        } catch let error as RestoreError where error == .originalFolderNotRecorded {
            // Already a complete, plain explanation; show it without a prefix.
            message = error.localizedDescription
        } catch { message = "Could not restore file: \(error.localizedDescription)" }
    }

    /// Cleanup of settled undo history. Failure never undoes the completed
    /// work, so callers surface it as a note instead of failing the operation.
    /// Only called while `busy` is held, after journal entries are settled.
    private func pruneJournal() async -> Bool {
        do {
            try await journal.prune()
            return true
        } catch {
            return false
        }
    }

    public static func classifier(enabled: Bool) -> Layer2Classifier? {
        guard enabled, AppleClassificationEngine.isAvailable else { return nil }
        return Layer2Classifier(engine: AppleClassificationEngine())
    }

    public func configureAI(enabled: Bool) async {
        // Refresh the classifier configuration too, so the Media preference
        // (Video/Audio Tier 1 homes) is picked up without a relaunch.
        await planner.setConfiguration(Self.makeConfiguration(userRules: rules, defaults: defaults))
        await planner.setLayer2(Self.classifier(enabled: enabled), allowAutomatic: enabled)
    }

    public func recoverAndStart(manager: DownloadManager) async {
        busy = true
        defer { busy = false }
        do {
            _ = try await journal.reconcileUnfinished()
            let pruned = await pruneJournal()
            historyRecovered = true
            recoveryIssues = []
            message = nil
            await rebuildRecentLinks(manager: manager)
            startAutomaticSorting(manager: manager)
            if !pruned {
                message = "Sorting has started, but Holen could not clean up old undo history. Your files are safe."
            }
        } catch {
            historyRecovered = false
            recoveryIssues = (try? await journal.recoveryIssues()) ?? []
            await refreshHistory()
            pauseWatching()
            message = "Sorting is paused because undo history could not be recovered: \(error.localizedDescription)"
        }
    }

    /// Self-heals the Recent Downloads links after a restart: files the
    /// journal moved and downloads Holen itself finished get a link if
    /// one is missing (app quit mid-add, lost index), while watcher-only
    /// entries are preserved (no tracked-path pruning here).
    private func rebuildRecentLinks(manager: DownloadManager) async {
        var items: [(originalURL: URL, addedAt: Date)] = []
        if let entries = try? await journal.entries() {
            for entry in entries where entry.status == .completed {
                if let destination = entry.destinationURL {
                    items.append((originalURL: destination, addedAt: entry.timestamp))
                }
            }
        }
        for download in manager.downloads where download.status == .completed {
            items.append((originalURL: download.destination, addedAt: download.finishedAt ?? download.addedAt))
        }
        _ = await recent.ensureLinked(items)
    }

    public func resolve(_ issue: RecoveryIssue, manager: DownloadManager) async {
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        busy = true
        do {
            try await journal.resolveRecovery(issue)
            busy = false
            await recoverAndStart(manager: manager)
            await refreshHistory()
        } catch {
            busy = false
            message = "Could not record your decision: \(error.localizedDescription)"
        }
    }

    /// Records that automatic watching should be on and arms it as soon as
    /// onboarding and history recovery allow. Safe to call in any order:
    /// before recovery finishes it only records the intent, and
    /// `recoverAndStart` arms watching when recovery completes.
    public func requestAutomaticSorting(manager: DownloadManager) {
        startAutomaticSorting(manager: manager)
    }

    public func startAutomaticSorting(manager: DownloadManager) {
        automationManager = manager
        guard onboardingComplete else { return }
        watchingRequested = true
        guard historyRecovered else {
            message = "Sorting is paused because undo history has not been recovered. Check the original and destination folders, then choose Retry Recovery."
            return
        }
        let roots = watchedRoots(for: manager)
        let keys = roots.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        if watchedRootsKey != keys || watcher == nil {
            watcher?.stop()
            watchedRootsKey = keys
            let watcher = DirectoryWatcher(roots: roots) { [weak self, weak manager] _ in
                Task { @MainActor in
                    guard let self, let manager else { return }
                    await self.scanAutomatically(manager: manager)
                }
            }
            self.watcher = watcher
            watcher.start()
        }
        isWatching = true
        onWatchedRootsChanged?(roots)
        guard automaticTask == nil else { return }
        automaticTask = Task { [weak self, weak manager] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self, let manager else { return }
                await self.scanAutomatically(manager: manager)
            }
        }
    }

    public func pauseWatching() {
        watchingRequested = false
        watcher?.stop()
        watcher = nil
        automaticTask?.cancel()
        automaticTask = nil
        watchedRootsKey = []
        isWatching = false
        onWatchedRootsChanged?([])
    }

    private func scanAutomatically(manager: DownloadManager) async {
        guard isWatching, !busy, !scanInProgress else { return }
        scanInProgress = true
        defer { scanInProgress = false }
        for root in watchedRoots(for: manager) {
            let results = await planner.autoSortNewFiles(in: root)
            for moved in results.flatMap(\.moved) {
                autoSortedNotice = AutoSortedNotice(
                    entryID: moved.entryID,
                    fileName: moved.sourceURL.lastPathComponent,
                    folderName: moved.destinationURL.deletingLastPathComponent().lastPathComponent
                )
                onAutoSorted?(moved.destinationURL)
            }
            if let failure = results.flatMap(\.failures).first {
                if failure.recoveryRequired {
                    await recoverAndStart(manager: manager)
                    return
                }
                pauseWatching()
                message = "Automatic sorting paused. \(failure.item.sourceURL.lastPathComponent): \(failure.errorDescription)"
                return
            }
            await runExtractInstallPass(manager: manager, movedDestinations: results.flatMap(\.moved).map(\.destinationURL))
        }
        runFileAgingIfDue(manager: manager, force: false)
    }

    private func runFileAgingIfDue(manager: DownloadManager, force: Bool) {
        guard defaults.bool(forKey: Self.fileAgingEnabledKey), !agingRules.isEmpty else { return }
        if !force, let last = lastAgingSweep, Date().timeIntervalSince(last) < 86_400 { return }
        lastAgingSweep = Date()
        for root in watchedRoots(for: manager) {
            let found = FileAging.candidates(in: root, rules: agingRules)
            guard !found.isEmpty else { continue }
            _ = FileAging.apply(found, root: root)
        }
    }

    /// Opt-in post-sort automation: extract newly sorted archives and
    /// install newly sorted DMGs. Each file (by name+size+mtime
    /// fingerprint) is attempted at most once per five minutes, so a
    /// still-downloading or corrupt file is retried later, not hammered.
    private func runExtractInstallPass(manager: DownloadManager, movedDestinations: [URL]) async {
        let extractOn = defaults.bool(forKey: Self.autoExtractArchivesKey)
        let installOn = defaults.bool(forKey: Self.autoInstallDMGsKey)
        guard extractOn || installOn else { return }
        let trashArchive = defaults.bool(forKey: Self.autoExtractTrashKey)
        let trashDMG = defaults.bool(forKey: Self.autoInstallTrashKey)
        let runningBundleIDs = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier))
        let fm = FileManager.default
        for root in watchedRoots(for: manager) {
            let candidates = AutomationCandidates.collect(root: root, movedDestinations: movedDestinations)
            for url in candidates {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = values.fileSize, let modified = values.contentModificationDate else { continue }
                let fingerprint = "\(url.lastPathComponent)|\(size)|\(modified.timeIntervalSince1970)"
                if let attempted = automationAttempts[fingerprint], Date().timeIntervalSince(attempted) < 300 { continue }
                let ext = url.pathExtension.lowercased()
                if extractOn, ArchiveExtractor.isSupportedArchive(url) {
                    automationAttempts[fingerprint] = Date()
                    _ = try? await Task.detached(priority: .utility) {
                        try ArchiveExtractor.extractArchive(url, moveSourceToTrash: trashArchive)
                    }.value
                } else if installOn, ext == "dmg" {
                    automationAttempts[fingerprint] = Date()
                    let appsDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
                    let outcome = try? await Task.detached(priority: .utility) {
                        try DMGInstaller.installApps(fromDmg: url, to: appsDir) { bundleID in
                            bundleID.map { runningBundleIDs.contains($0) } ?? false
                        }
                    }.value
                    if let outcome, !outcome.installed.isEmpty, trashDMG {
                        try? fm.trashItem(at: url, resultingItemURL: nil)
                    }
                }
            }
        }
    }

    public func preview(_ root: URL) async {
        guard !busy else { return }
        busy = true
        let filePlan = await planner.preview(in: root)
        let allowed = await allowedFolders(in: root)
        let folders = FolderTidyPlanner.plan(in: root, allowedFolders: allowed)
        var unapproved: [URL] = []
        for dest in folders.existingDestinationDirectories() {
            if !(await mover.isExistingFolderApproved(dest)) {
                unapproved.append(dest)
            }
        }
        plan = filePlan
        folderPlan = folders
        unapprovedFolderDestinations = unapproved
        busy = false
    }
    public func include(_ id: UUID, _ value: Bool) { plan?.setIncluded(value, for: id) }
    public func setFolderIncluded(_ id: UUID, _ value: Bool) {
        guard var current = folderPlan,
              let idx = current.items.firstIndex(where: { $0.id == id }),
              !current.items[idx].isActionLocked else { return }
        current.items[idx].isIncluded = value
        folderPlan = current
        Task { await refreshUnapprovedFolderDestinations(for: current) }
    }
    public func setFolderAction(_ id: UUID, _ action: FolderTidyAction) {
        guard var current = folderPlan,
              let idx = current.items.firstIndex(where: { $0.id == id }),
              !current.items[idx].isActionLocked else { return }
        current.items[idx].selectedAction = action
        current.items[idx].isIncluded = (action != .keepAtRoot)
        folderPlan = current
        Task { await refreshUnapprovedFolderDestinations(for: current) }
    }
    private func refreshUnapprovedFolderDestinations(for current: FolderTidyPlan) async {
        var unapproved: [URL] = []
        for dest in current.existingDestinationDirectories() {
            if !(await mover.isExistingFolderApproved(dest)) {
                unapproved.append(dest)
            }
        }
        if folderPlan == current {
            unapprovedFolderDestinations = unapproved
        }
    }
    public func apply(_ approvals: Set<URL>) async {
        guard historyRecovered else { message = "Resolve the interrupted file operation before continuing."; return }
        guard !busy, !scanInProgress else { message = "A file check is running. Please retry in a moment."; return }
        guard plan != nil || folderPlan != nil else { return }
        busy = true
        var fileSummary = ""
        var movedAny = false
        var movedDestinations: [URL] = []

        if let plan {
            let result = await planner.apply(plan, approvedExistingFolders: approvals)
            movedAny = movedAny || !result.moved.isEmpty
            movedDestinations = result.moved.map(\.destinationURL)
            let pruned = await pruneJournal()
            fileSummary = Self.applySummary(result: result, pruned: pruned)
        }

        if let folderPlan, !folderPlan.actionableItems.isEmpty {
            for folder in approvals {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue {
                    _ = await mover.approveExistingFolder(folder)
                }
            }
            let folderResult = await FolderTidyPlanner.apply(
                plan: folderPlan,
                mover: mover,
                journal: journal
            )
            movedAny = movedAny || folderResult.totalMoved > 0
            var parts: [String] = []
            if !folderResult.movedFolders.isEmpty {
                parts.append("Moved \(folderResult.movedFolders.count) folder\(folderResult.movedFolders.count == 1 ? "" : "s") intact")
            }
            if !folderResult.unpackedFiles.isEmpty {
                parts.append("sorted \(folderResult.unpackedFiles.count) file\(folderResult.unpackedFiles.count == 1 ? "" : "s") from subfolders")
            }
            if !folderResult.keptNonEmptyFolders.isEmpty {
                parts.append("kept \(folderResult.keptNonEmptyFolders.count) folder\(folderResult.keptNonEmptyFolders.count == 1 ? "" : "s")")
            }
            if !folderResult.failures.isEmpty {
                parts.append("\(folderResult.failures.count) folder error\(folderResult.failures.count == 1 ? "" : "s")")
            }
            if !parts.isEmpty {
                let folderLine = parts.joined(separator: ", ") + "."
                fileSummary = fileSummary.isEmpty ? folderLine : "\(fileSummary) \(folderLine)"
            }
        }

        showRestoreAction = movedAny
        await refreshHistory()
        message = fileSummary.isEmpty ? "Nothing was moved." : fileSummary
        self.plan = nil
        self.folderPlan = nil
        self.unapprovedFolderDestinations = []
        folderRevision += 1
        busy = false
        if let manager = automationManager, !movedDestinations.isEmpty {
            await runExtractInstallPass(manager: manager, movedDestinations: movedDestinations)
        }
    }

    /// Apply result text with concrete skip reasons, so a preview that
    /// promised N files never collapses into unexplained "Skipped N".
    /// Long skip lists are capped at five entries plus a remainder count.
    public static func applySummary(result: SweepApplyResult, pruned: Bool) -> String {
        var details: [String] = []
        for skipped in result.skippedGateOrChanged {
            details.append("\(skipped.sourceURL.lastPathComponent) — \(skipped.reason)")
        }
        for item in result.skippedAwaitingFolderApproval {
            details.append("\(item.sourceURL.lastPathComponent) — needs approval for \(item.destinationFolderName)")
        }
        for item in result.skippedExcluded {
            details.append("\(item.sourceURL.lastPathComponent) — excluded in preview")
        }
        var text = "Moved \(result.moved.count) file\(result.moved.count == 1 ? "" : "s"). Skipped \(details.count). Failed \(result.failures.count)."
        if !pruned { text += " Holen could not clean up old undo history." }
        if !details.isEmpty {
            let shown = Array(details.prefix(5))
            text += " Skipped: " + shown.joined(separator: "; ")
            if details.count > shown.count { text += "; and \(details.count - shown.count) more" }
            text += "."
        }
        if let failure = result.failures.first {
            text += " \(failure.item.sourceURL.lastPathComponent): \(failure.errorDescription)"
        }
        return text
    }
}
