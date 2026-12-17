import AppKit
import CoreFoundation
import Foundation

/// Abstracts reading and writing the Dock `persistent-others` array so production uses
/// `CFPreferences` (`com.apple.dock`) while unit tests use an isolated temporary plist file.
public protocol DockPreferencesBackend: Sendable {
    func readPersistentOthers() throws -> [[String: Any]]
    func writePersistentOthers(_ items: [[String: Any]]) throws
    func exportFullBackup(to url: URL) throws
}

public enum DockStackError: LocalizedError, Equatable {
    case invalidDockPreferences
    case bookmarkCreationFailed(String)
    case recentTileAlreadyExists

    public var errorDescription: String? {
        switch self {
        case .invalidDockPreferences:
            "Unable to read Dock preferences."
        case .bookmarkCreationFailed(let path):
            "Unable to create Dock bookmark for \(path)."
        case .recentTileAlreadyExists:
            "Holen is already in your Dock."
        }
    }
}

/// Production backend writing through macOS `CFPreferences` API (`AD-22`).
public struct CFPreferencesDockBackend: DockPreferencesBackend {
    public let domain: String

    public init(domain: String = "com.apple.dock") {
        self.domain = domain
    }

    public func readPersistentOthers() throws -> [[String: Any]] {
        CFPreferencesAppSynchronize(domain as CFString)
        guard let raw = CFPreferencesCopyAppValue("persistent-others" as CFString, domain as CFString) else {
            return []
        }
        guard let array = raw as? [[String: Any]] else {
            throw DockStackError.invalidDockPreferences
        }
        return array
    }

    public func writePersistentOthers(_ items: [[String: Any]]) throws {
        CFPreferencesSetAppValue("persistent-others" as CFString, items as CFArray, domain as CFString)
        guard CFPreferencesAppSynchronize(domain as CFString) else {
            throw DockStackError.invalidDockPreferences
        }
    }

    public func exportFullBackup(to url: URL) throws {
        CFPreferencesAppSynchronize(domain as CFString)
        let dict = CFPreferencesCopyMultiple(nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Isolated plist-file backend for safe unit testing without touching real `com.apple.dock.plist`.
public struct PlistFileDockBackend: DockPreferencesBackend {
    public let plistURL: URL

    public init(plistURL: URL) {
        self.plistURL = plistURL
    }

    public func readPersistentOthers() throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return [] }
        let data = try Data(contentsOf: plistURL)
        guard !data.isEmpty else { return [] }
        guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DockStackError.invalidDockPreferences
        }
        guard let raw = root["persistent-others"] else { return [] }
        guard let items = raw as? [[String: Any]] else {
            throw DockStackError.invalidDockPreferences
        }
        return items
    }

    public func writePersistentOthers(_ items: [[String: Any]]) throws {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            if !data.isEmpty {
                guard let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw DockStackError.invalidDockPreferences
                }
                root = parsed
            }
        }
        root["persistent-others"] = items
        let encoded = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: plistURL, options: .atomic)
    }

    public func exportFullBackup(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            try data.write(to: url, options: .atomic)
        } else {
            let encoded = try PropertyListSerialization.data(fromPropertyList: [:], format: .xml, options: 0)
            try encoded.write(to: url, options: .atomic)
        }
    }
}

public struct DockSwapMetadata: Codable, Equatable, Sendable {
    public var isActive: Bool
    public var addedNewTile: Bool
    public var recentFolderPath: String
    public var originalEntryPlistData: Data?
    public var fullBackupPath: String
    public var swappedEntryPlistData: Data?

    public init(
        isActive: Bool,
        addedNewTile: Bool,
        recentFolderPath: String,
        originalEntryPlistData: Data?,
        fullBackupPath: String,
        swappedEntryPlistData: Data? = nil
    ) {
        self.isActive = isActive
        self.addedNewTile = addedNewTile
        self.recentFolderPath = recentFolderPath
        self.originalEntryPlistData = originalEntryPlistData
        self.fullBackupPath = fullBackupPath
        self.swappedEntryPlistData = swappedEntryPlistData
    }
}

public enum DockDisableOutcome: Equatable, Sendable {
    case restoredOriginal
    case removedAddedTile
    case leftUntouchedUserModified
    case alreadyInactive
}

/// Manages swapping Apple's Dock `Downloads` stack to Stow's APFS-hardlinked `Recent Downloads` folder
/// and selectively restoring only that single entry on disable (AD-22 / §6A.3).
public actor DockStackManager {
    public static let enabledKey = "showRecentDownloadsInDock"
    /// Display name of Holen's Dock stack tile. The folder on disk keeps
    /// its internal name; only the Dock label (and folder icon) changed
    /// when the tile was renamed from "Recent Downloads" to "Holen".
    public static let tileLabel = "Holen"
    /// `displayas` value that renders the folder icon in front of the
    /// Dock tile (Folder display) instead of the newest file (Stack).
    public static let folderDisplayValue = 1

    public let backend: any DockPreferencesBackend
    public let supportDirectory: URL
    public let downloadsDirectory: URL
    public let recentDirectory: URL

    private let stateURL: URL
    private let fullBackupURL: URL
    private let restartDockHandler: @Sendable () -> Void
    private let folderIconApplier: @Sendable (URL) -> Void
    private let bookmarkBuilder: @Sendable (URL) -> Data?
    private let dockProcessIDProvider: @Sendable () -> Int32?
    private let settleAfterRestartHandler: @Sendable (Int32?) -> Void
    private let maxRestartAttempts: Int
    private let adoptionGraceBeforeRestart: TimeInterval

    public init(
        backend: any DockPreferencesBackend = CFPreferencesDockBackend(),
        supportDirectory: URL,
        downloadsDirectory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0],
        recentDirectory: URL,
        restartDock: (@Sendable () -> Void)? = nil,
        folderIconApplier: (@Sendable (URL) -> Void)? = nil,
        bookmarkBuilder: (@Sendable (URL) -> Data?)? = nil,
        dockProcessID: (@Sendable () -> Int32?)? = nil,
        settleAfterRestart: (@Sendable (Int32?) -> Void)? = nil,
        maxEnableRestartAttempts: Int = 3
    ) {
        let usesDefaultRestart = restartDock == nil
        let resolvedProcessIDProvider: @Sendable () -> Int32?
        if let dockProcessID {
            resolvedProcessIDProvider = dockProcessID
        } else if usesDefaultRestart {
            resolvedProcessIDProvider = { Self.defaultDockProcessID() }
        } else {
            resolvedProcessIDProvider = { nil }
        }
        self.backend = backend
        self.supportDirectory = supportDirectory
        self.downloadsDirectory = downloadsDirectory
        self.recentDirectory = recentDirectory
        self.stateURL = supportDirectory.appendingPathComponent("dock-swap-state.json")
        self.fullBackupURL = supportDirectory.appendingPathComponent("com.apple.dock.backup.plist")
        self.restartDockHandler = restartDock ?? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            process.arguments = ["Dock"]
            try? process.run()
            process.waitUntilExit()
        }
        self.bookmarkBuilder = bookmarkBuilder ?? { url in
            try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        // Custom restart handlers (tests/harness) skip the real folder
        // icon write unless a fake applier is injected; the production
        // path stamps the Holen app icon on the Recent folder so the
        // Dock tile wears it in front of the stack.
        if let folderIconApplier {
            self.folderIconApplier = folderIconApplier
        } else if usesDefaultRestart {
            self.folderIconApplier = { folder in Self.applyHolenFolderIcon(to: folder) }
        } else {
            self.folderIconApplier = { _ in }
        }
        self.dockProcessIDProvider = resolvedProcessIDProvider
        if let settleAfterRestart {
            self.settleAfterRestartHandler = settleAfterRestart
        } else if usesDefaultRestart {
            self.settleAfterRestartHandler = { before in
                Self.waitForNewDockProcess(before: before, provider: resolvedProcessIDProvider)
            }
        } else {
            // Custom restart handlers (tests/harness) settle instantly;
            // the post-restart readback in commitEnable still verifies.
            self.settleAfterRestartHandler = { _ in }
        }
        self.maxRestartAttempts = max(1, maxEnableRestartAttempts)
        // Real Dock only: a brief pause between the verified write and
        // the restart lets the running Dock adopt the new tiles into
        // memory, so its exit-time preference write carries them
        // instead of the stale set. Custom restart handlers skip it.
        self.adoptionGraceBeforeRestart = usesDefaultRestart ? 0.75 : 0
    }

    /// Current Dock process ID via `pgrep -x Dock`, or nil when the Dock
    /// is not running / cannot be identified.
    private static func defaultDockProcessID() -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "Dock"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.split(separator: "\n").first.flatMap { Int32($0) }
    }

    /// Waits until a *new* Dock process replaces `before` (bounded),
    /// then a short grace period for the Dock to finish loading and
    /// `cfprefsd` to settle before the caller reads preferences back.
    private static func waitForNewDockProcess(before: Int32?, provider: @Sendable () -> Int32?) {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let pid = provider(), pid != before { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    public func currentState() -> DockSwapMetadata? {
        loadState()
    }

    /// Detects whether the user manually changed or removed Stow's swapped Dock tile.
    public func isSwappedTileIntact() throws -> Bool {
        guard let state = loadState(), state.isActive else { return false }
        let items = try backend.readPersistentOthers()
        return findTileIndex(in: items, matchingDirectoryPath: state.recentFolderPath) != nil
    }

    /// Stamps the Holen app icon onto the Recent folder so the Dock
    /// stack tile shows Holen's icon in front. The Recent store never
    /// deletes untracked files, so the `Icon\r` file survives pruning.
    private static func applyHolenFolderIcon(to folder: URL) {
        let appPath = Bundle.main.bundleURL.path.contains(".app")
            ? Bundle.main.bundlePath
            : "/Applications/Holen.app"
        guard FileManager.default.fileExists(atPath: appPath) else { return }
        let icon = NSWorkspace.shared.icon(forFile: appPath)
        _ = NSWorkspace.shared.setIcon(icon, forFile: folder.path, options: [])
    }

    /// Backs up `com.apple.dock.plist` + original Downloads entry, swaps only the Downloads entry to `recentDirectory`,
    /// preserving the user's Dock view style and Date Added sort order, and restarts the Dock
    /// (with a bounded post-restart verify/rewrite retry, see `commitEnable`).
    ///
    /// Idempotent and self-repairing: an intact swap is a no-op, a missing
    /// state file adopts the existing Recent tile instead of duplicating
    /// it, duplicates collapse to one, and the original Downloads entry
    /// is recovered from state (or, only when state was lost entirely,
    /// from the full backup) so disable can always restore it.
    ///
    /// Stamps the Holen app icon onto the Recent folder so the Dock
    /// tile shows Holen's icon in front (see `applyHolenFolderIcon`).
    @discardableResult
    public func enable() throws -> DockSwapMetadata {
        try FileManager.default.createDirectory(at: recentDirectory, withIntermediateDirectories: true)
        folderIconApplier(recentDirectory)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        let priorState = loadState()
        let items = try backend.readPersistentOthers()
        let recentPaths = [recentDirectory.path] + (priorState.map { [$0.recentFolderPath] } ?? [])
        let recentIndexes = findTileIndexes(in: items, matchingDirectoryPaths: recentPaths)
        var foundDownloadsIndex = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)
        if let found = foundDownloadsIndex, recentIndexes.contains(found) { foundDownloadsIndex = nil }
        let downloadsIndex = foundDownloadsIndex

        if !recentIndexes.isEmpty {
            // A Recent tile already sits in the Dock next to a separate
            // Downloads stack, with no active Holen swap: that tile is
            // the user's own. Never touch the Dock in that case.
            if downloadsIndex != nil && priorState?.isActive != true {
                throw DockStackError.recentTileAlreadyExists
            }

            let first = recentIndexes[0]
            let existingTile = items[first]
            let currentDownloadsTile = downloadsIndex.map { items[$0] }
            let recoveredOriginal = recoveredOriginalTile(state: priorState, currentDownloadsTile: currentDownloadsTile, allowBackup: priorState == nil)
            // If the user re-added their own Downloads stack while the
            // swap was active, that stack now stands on its own: turning
            // the feature off must remove the Recent tile, not recreate
            // a second Downloads stack from the saved entry.
            let addedNewTile = downloadsIndex != nil || recoveredOriginal == nil
            let originalEntryData = downloadsIndex != nil ? nil : recoveredOriginal.flatMap { try? plistData(for: $0) }
            let state = DockSwapMetadata(
                isActive: true,
                addedNewTile: addedNewTile,
                recentFolderPath: recentDirectory.path,
                originalEntryPlistData: originalEntryData,
                fullBackupPath: priorState?.fullBackupPath ?? fullBackupURL.path,
                swappedEntryPlistData: try plistData(for: existingTile)
            )

            let priorPath = priorState?.recentFolderPath ?? recentDirectory.path
            let pathIsCurrent = canonicalDirPath(URL(fileURLWithPath: priorPath)) == canonicalDirPath(recentDirectory)
            let arrangement = (existingTile["tile-data"] as? [String: Any])?["arrangement"] as? Int
            // A tile written by an older build may still say "Recent
            // Downloads" or use Stack display: rewrite Holen's own
            // active swap to the "Holen" label in Folder display. An
            // adopted tile with no state is the user's own and is kept.
            let existingLabel = (existingTile["tile-data"] as? [String: Any])?["file-label"] as? String
            let existingDisplay = (existingTile["tile-data"] as? [String: Any])?["displayas"] as? Int
            let needsRewrite = recentIndexes.count > 1 || !pathIsCurrent || (priorState == nil && arrangement != 2)
                || (priorState?.isActive == true && (existingLabel != Self.tileLabel || existingDisplay != Self.folderDisplayValue))

            if !needsRewrite {
                if priorState?.isActive == true, downloadsIndex == nil {
                    return priorState!
                }
                try saveState(state)
                return state
            }

            if priorState?.isActive != true {
                try backend.exportFullBackup(to: fullBackupURL)
            }
            let newTile = try makeStowTile(preservingStyleFrom: existingTile)
            var newItems = items
            newItems[first] = newTile
            for index in recentIndexes.dropFirst().reversed() {
                newItems.remove(at: index)
            }
            let newState = DockSwapMetadata(
                isActive: true,
                addedNewTile: addedNewTile,
                recentFolderPath: recentDirectory.path,
                originalEntryPlistData: originalEntryData,
                fullBackupPath: fullBackupURL.path,
                swappedEntryPlistData: try plistData(for: newTile)
            )
            try commitEnable(newItems: newItems, state: newState, priorState: priorState, originalItems: items)
            return newState
        }

        // No Recent tile: swap the Downloads tile in place, or add one
        // when the user has no Downloads stack. When the swap was active
        // but its tile was removed, the saved original entry (if any) is
        // preserved so a later disable still restores the stack.
        let currentDownloadsTile = downloadsIndex.map { items[$0] }
        let recoveredOriginal = recoveredOriginalTile(state: priorState, currentDownloadsTile: currentDownloadsTile, allowBackup: false)
        let addedNewTile = recoveredOriginal == nil
        let newTile = try makeStowTile(preservingStyleFrom: currentDownloadsTile)

        if priorState?.isActive != true {
            try backend.exportFullBackup(to: fullBackupURL)
        }
        let state = DockSwapMetadata(
            isActive: true,
            addedNewTile: addedNewTile,
            recentFolderPath: recentDirectory.path,
            originalEntryPlistData: recoveredOriginal.flatMap { try? plistData(for: $0) },
            fullBackupPath: fullBackupURL.path,
            swappedEntryPlistData: try plistData(for: newTile)
        )
        var newItems = items
        if let downloadsIndex {
            newItems[downloadsIndex] = newTile
        } else {
            newItems.append(newTile)
        }
        try commitEnable(newItems: newItems, state: state, priorState: priorState, originalItems: items)
        return state
    }

    /// Merges a disable rewrite into the *current* Dock items for a
    /// retry: every tile identical to Holen's swapped tile is removed,
    /// or the first such slot is replaced with the restored original.
    /// Unrelated tiles in `current` are preserved exactly.
    private func mergedDisableItems(current: [[String: Any]], swappedTile: [String: Any], restoredTile: [String: Any]?) -> [[String: Any]] {
        var result = current
        let swappedIndexes = result.indices.filter { isSameTile(result[$0], swappedTile) }
        guard let first = swappedIndexes.first else { return result }
        if let restoredTile {
            result[first] = restoredTile
            for index in swappedIndexes.dropFirst().reversed() {
                result.remove(at: index)
            }
        } else {
            for index in swappedIndexes.reversed() {
                result.remove(at: index)
            }
        }
        return result
    }

    /// Restores ONLY the saved original Downloads tile (or removes the added tile), preserving any unrelated
    /// Dock changes made while Stow was active. If the user altered/removed the tile themselves, leaves the Dock untouched.
    /// The restore is verified after the Dock restart with bounded
    /// rewrite/retry, mirroring `commitEnable` (see inline notes).
    @discardableResult
    public func disable() throws -> DockDisableOutcome {
        guard var state = loadState(), state.isActive else {
            return .alreadyInactive
        }

        let items = try backend.readPersistentOthers()
        let recentPaths = [state.recentFolderPath, recentDirectory.path]
        let recentIndexes = findTileIndexes(in: items, matchingDirectoryPaths: recentPaths)
        guard let stowIdx = recentIndexes.first else {
            // User already removed or changed the Downloads tile themselves: do not touch the Dock.
            state.isActive = false
            try saveState(state)
            return .leftUntouchedUserModified
        }

        guard let swappedData = state.swappedEntryPlistData,
              let swappedTile = try PropertyListSerialization.propertyList(from: swappedData, format: nil) as? [String: Any],
              isSameTile(items[stowIdx], swappedTile) else {
            state.isActive = false
            try saveState(state)
            return .leftUntouchedUserModified
        }

        // If the user re-added their own Downloads stack while the swap
        // was active, removing the Recent tile preserves it; restoring
        // the saved entry would duplicate the stack.
        let downloadsTile = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)
        let downloadsElsewhere = downloadsTile.map { $0 != stowIdx } ?? false

        var newItems = items
        // Collapse any exact duplicate copies of Holen's tile (all but
        // the first); a differently-styled duplicate is the user's and stays.
        let duplicateIndexes = recentIndexes.dropFirst().filter { isSameTile(items[$0], swappedTile) }
        for index in duplicateIndexes.reversed() {
            newItems.remove(at: index)
        }

        let outcome: DockDisableOutcome
        var restoredTileForVerify: [String: Any]?
        if state.addedNewTile || downloadsElsewhere {
            newItems.remove(at: stowIdx)
            outcome = .removedAddedTile
        } else if let data = state.originalEntryPlistData,
                  let restoredTile = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            newItems[stowIdx] = restoredTile
            restoredTileForVerify = restoredTile
            outcome = .restoredOriginal
        } else {
            newItems.remove(at: stowIdx)
            outcome = .removedAddedTile
        }

        // Mirrors commitEnable's restart race handling (live QA:
        // disable reverted on 1 of 4 runs when the outgoing Dock
        // wrote its stale tiles back over the restore). The write is
        // verified before the restart, the Dock settles (new PID)
        // after it, and the result is read back: the swapped tile
        // must be gone and, for a restore, the original tile present.
        // A reverted write is merged into the current items and
        // retried, bounded by maxRestartAttempts. State is marked
        // inactive only after a verified post-restart readback; any
        // failure leaves it active so the user can retry disable.
        func disableIsVerified(in items: [[String: Any]]) -> Bool {
            if items.contains(where: { isSameTile($0, swappedTile) }) { return false }
            if outcome == .restoredOriginal, let restoredTileForVerify {
                return items.contains { isSameTile($0, restoredTileForVerify) }
            }
            return true
        }

        var itemsToWrite = newItems
        var attempt = 0
        while attempt < maxRestartAttempts {
            attempt += 1
            try backend.writePersistentOthers(itemsToWrite)
            let preRestart = try backend.readPersistentOthers()
            guard disableIsVerified(in: preRestart) else {
                throw DockStackError.invalidDockPreferences
            }
            if adoptionGraceBeforeRestart > 0 {
                Thread.sleep(forTimeInterval: adoptionGraceBeforeRestart)
            }
            let pidBeforeRestart = dockProcessIDProvider()
            restartDockHandler()
            settleAfterRestartHandler(pidBeforeRestart)

            let postRestart: [[String: Any]]
            do {
                postRestart = try backend.readPersistentOthers()
            } catch {
                if attempt >= maxRestartAttempts { throw error }
                itemsToWrite = newItems
                continue
            }
            if disableIsVerified(in: postRestart) {
                state.isActive = false
                try saveState(state)
                return outcome
            }
            itemsToWrite = mergedDisableItems(
                current: postRestart,
                swappedTile: swappedTile,
                restoredTile: outcome == .restoredOriginal ? restoredTileForVerify : nil
            )
        }
        throw DockStackError.invalidDockPreferences
    }

    // MARK: - Tile Helpers

    private func makeStowTile(preservingStyleFrom existing: [String: Any]?) throws -> [String: Any] {
        var tile = existing ?? [:]
        tile["tile-type"] = "directory-tile"
        if tile["GUID"] == nil {
            tile["GUID"] = Int64.random(in: 1...Int64.max)
        }

        var tileData = (tile["tile-data"] as? [String: Any]) ?? [:]
        let recentURL = recentDirectory.standardizedFileURL
        let urlString = recentURL.absoluteString.hasSuffix("/") ? recentURL.absoluteString : recentURL.absoluteString + "/"
        tileData["file-data"] = [
            "_CFURLString": urlString,
            "_CFURLStringType": 15
        ]
        guard let bookmark = bookmarkBuilder(recentURL) else { throw DockStackError.bookmarkCreationFailed(recentURL.path) }
        tileData["book"] = bookmark
        tileData["file-label"] = Self.tileLabel
        // Date Added (2) is the feature's promise, so it is set outright.
        // Display is forced to Folder: in Stack mode the Dock puts the
        // newest file's icon in front of the tile (a random ZIP or PDF),
        // but Holen's own folder icon must stay in front instead.
        // Verified live on macOS 26 (17 Dec 2026): displayas 1 renders
        // the folder icon in front; 0 is Stack (newest file in front).
        // The show-as popup style is preserved from the original tile.
        tileData["arrangement"] = 2
        tileData["displayas"] = 1 // Folder: Holen icon always in front
        if tileData["showas"] == nil {
            tileData["showas"] = 1 // Fan
        }
        tile["tile-data"] = tileData
        return tile
    }

    private func findTileIndex(in items: [[String: Any]], matchingDirectoryPath targetPath: String) -> Int? {
        findTileIndexes(in: items, matchingDirectoryPaths: [targetPath]).first
    }

    private func findTileIndexes(in items: [[String: Any]], matchingDirectoryPaths targetPaths: [String]) -> [Int] {
        let targets = Set(targetPaths.map { canonicalDirPath(URL(fileURLWithPath: $0)) })
        return items.indices.filter { index in
            let item = items[index]
            guard (item["tile-type"] as? String) == "directory-tile",
                  let tileData = item["tile-data"] as? [String: Any] else {
                return false
            }
            if let fileData = tileData["file-data"] as? [String: Any],
               let rawString = fileData["_CFURLString"] as? String {
                let url = URL(string: rawString) ?? URL(fileURLWithPath: rawString)
                if targets.contains(canonicalDirPath(url)) { return true }
            }
            // Fall back to the bookmark: Dock may rewrite or drop the
            // path string, but the resolved bookmark still identifies
            // the folder the tile points at.
            if let book = tileData["book"] as? Data {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: book, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
                   targets.contains(canonicalDirPath(resolved)) {
                    return true
                }
            }
            return false
        }
    }

    /// Tile identity for restore. The Dock rewrites bookmark bytes and
    /// folder modification dates on its own as contents change, and may
    /// reformat the path string, so those are normalized away. Any real
    /// change (label, path, arrangement, display style) still counts as
    /// user-modified and is left untouched.
    private func isSameTile(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        canonicalTile(lhs).isEqual(canonicalTile(rhs))
    }

    private func canonicalTile(_ tile: [String: Any]) -> NSDictionary {
        var copy = tile
        if var tileData = copy["tile-data"] as? [String: Any] {
            let book = tileData["book"] as? Data
            tileData.removeValue(forKey: "book")
            tileData.removeValue(forKey: "parent-mod-date")
            tileData.removeValue(forKey: "file-mod-date")
            var fileData = (tileData["file-data"] as? [String: Any]) ?? [:]
            if let rawString = fileData["_CFURLString"] as? String {
                let url = URL(string: rawString) ?? URL(fileURLWithPath: rawString)
                fileData["_CFURLString"] = canonicalDirPath(url)
            } else if let book {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: book, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                    fileData["_CFURLString"] = canonicalDirPath(resolved)
                }
            }
            if fileData["_CFURLString"] != nil, fileData["_CFURLStringType"] == nil {
                fileData["_CFURLStringType"] = 15
            }
            tileData["file-data"] = fileData
            copy["tile-data"] = tileData
        }
        return NSDictionary(dictionary: copy)
    }

    private func canonicalDirPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    /// Merges the intended Recent tile into the *current* Dock items
    /// for a retry: replaces the first Recent tile (collapsing any
    /// duplicates), else swaps the Downloads tile in place, else
    /// appends. Unrelated tiles in `current` are preserved exactly.
    private func mergedEnableItems(current: [[String: Any]], desiredTile: [String: Any]) -> [[String: Any]] {
        var result = current
        let recentIndexes = findTileIndexes(in: result, matchingDirectoryPaths: [recentDirectory.path])
        if let first = recentIndexes.first {
            result[first] = desiredTile
            for index in recentIndexes.dropFirst().reversed() {
                result.remove(at: index)
            }
            return result
        }
        if let downloadsIndex = findTileIndex(in: result, matchingDirectoryPath: downloadsDirectory.path) {
            result[downloadsIndex] = desiredTile
        } else {
            result.append(desiredTile)
        }
        return result
    }

    /// Writes the new Dock value and state as one commit: state is saved
    /// first (so a crash cannot leave a tile with no restore info), the
    /// write is verified by reading back exactly one Recent tile, and
    /// the Dock restarts only after a verified write.
    ///
    /// Live QA (17 Dec 2026) caught a restart race: the outgoing Dock
    /// process writes its stale in-memory `persistent-others` back over
    /// the fresh write as it dies, so the pre-restart readback alone
    /// does not prove the tile stuck. After each restart this therefore
    /// settles (waits for the new Dock PID), reads back again, and if
    /// the tile was reverted, rewrites it merged into the current items
    /// and restarts once more, bounded by `maxRestartAttempts`.
    /// A write/readback failure before any restart rolls preferences
    /// and state back immediately; exhausting the retries does the
    /// same and throws.
    private func commitEnable(newItems: [[String: Any]], state: DockSwapMetadata, priorState: DockSwapMetadata?, originalItems: [[String: Any]]) throws {
        guard let desiredIndex = findTileIndex(in: newItems, matchingDirectoryPath: recentDirectory.path) else {
            throw DockStackError.invalidDockPreferences
        }
        let desiredTile = newItems[desiredIndex]
        try saveState(state)

        func rollback() {
            try? backend.writePersistentOthers(originalItems)
            if let priorState {
                try? saveState(priorState)
            } else {
                try? removeState()
            }
        }

        var itemsToWrite = newItems
        var attempt = 0
        while attempt < maxRestartAttempts {
            attempt += 1
            do {
                try backend.writePersistentOthers(itemsToWrite)
                let readback = try backend.readPersistentOthers()
                guard findTileIndexes(in: readback, matchingDirectoryPaths: [recentDirectory.path]).count == 1 else {
                    throw DockStackError.invalidDockPreferences
                }
            } catch {
                rollback()
                throw error
            }

            if adoptionGraceBeforeRestart > 0 {
                Thread.sleep(forTimeInterval: adoptionGraceBeforeRestart)
            }
            let pidBeforeRestart = dockProcessIDProvider()
            restartDockHandler()
            settleAfterRestartHandler(pidBeforeRestart)

            let postRestart: [[String: Any]]
            do {
                postRestart = try backend.readPersistentOthers()
            } catch {
                if attempt >= maxRestartAttempts {
                    rollback()
                    throw error
                }
                itemsToWrite = newItems
                continue
            }
            if findTileIndexes(in: postRestart, matchingDirectoryPaths: [recentDirectory.path]).count == 1 {
                return
            }
            // The outgoing Dock overwrote the write with its stale
            // tiles. Rewrite merged into what the Dock holds now and
            // restart again, while attempts remain.
            itemsToWrite = mergedEnableItems(current: postRestart, desiredTile: desiredTile)
        }
        rollback()
        throw DockStackError.invalidDockPreferences
    }

    /// The Downloads tile to restore on disable. A tile currently in
    /// the Dock wins; an active swap's saved entry is authoritative
    /// (including "there was none"); the full backup is consulted only
    /// when the caller allows it, i.e. the state file was lost entirely.
    private func recoveredOriginalTile(state: DockSwapMetadata?, currentDownloadsTile: [String: Any]?, allowBackup: Bool) -> [String: Any]? {
        if let currentDownloadsTile { return currentDownloadsTile }
        if let state {
            if let data = state.originalEntryPlistData,
               let tile = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                return tile
            }
            if state.isActive { return nil }
        }
        guard allowBackup else { return nil }
        return originalTileFromBackup(state: state)
    }

    private func originalTileFromBackup(state: DockSwapMetadata?) -> [String: Any]? {
        let url = URL(fileURLWithPath: state?.fullBackupPath ?? fullBackupURL.path)
        guard let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let items = root["persistent-others"] as? [[String: Any]],
              let index = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path) else {
            return nil
        }
        return items[index]
    }

    private func plistData(for tile: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: tile, format: .binary, options: 0)
    }

    private func removeState() throws {
        if FileManager.default.fileExists(atPath: stateURL.path) {
            try FileManager.default.removeItem(at: stateURL)
        }
    }

    private func loadState() -> DockSwapMetadata? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(DockSwapMetadata.self, from: data)
    }

    private func saveState(_ state: DockSwapMetadata) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
    }
}
