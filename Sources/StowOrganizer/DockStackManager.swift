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

    public var errorDescription: String? {
        switch self {
        case .invalidDockPreferences:
            "Unable to read Dock preferences."
        case .bookmarkCreationFailed(let path):
            "Unable to create Dock bookmark for \(path)."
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
        return root["persistent-others"] as? [[String: Any]] ?? []
    }

    public func writePersistentOthers(_ items: [[String: Any]]) throws {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: plistURL.path),
           let data = try? Data(contentsOf: plistURL),
           !data.isEmpty,
           let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            root = parsed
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

    public let backend: any DockPreferencesBackend
    public let supportDirectory: URL
    public let downloadsDirectory: URL
    public let recentDirectory: URL

    private let stateURL: URL
    private let fullBackupURL: URL
    private let restartDockHandler: @Sendable () -> Void
    private let bookmarkBuilder: @Sendable (URL) -> Data?

    public init(
        backend: any DockPreferencesBackend = CFPreferencesDockBackend(),
        supportDirectory: URL,
        downloadsDirectory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0],
        recentDirectory: URL,
        restartDock: (@Sendable () -> Void)? = nil,
        bookmarkBuilder: (@Sendable (URL) -> Data?)? = nil
    ) {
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

    /// Backs up `com.apple.dock.plist` + original Downloads entry, swaps only the Downloads entry to `recentDirectory`,
    /// preserving the user's Dock view style and Date Added sort order, and restarts the Dock once.
    @discardableResult
    public func enable() throws -> DockSwapMetadata {
        try FileManager.default.createDirectory(at: recentDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        var items = try backend.readPersistentOthers()

        // Already swapped and intact: no-op without restarting Dock unnecessarily.
        if let existingState = loadState(),
           existingState.isActive,
           findTileIndex(in: items, matchingDirectoryPath: recentDirectory.path) != nil {
            return existingState
        }

        // 1. Save full backup before mutating Dock preferences.
        try backend.exportFullBackup(to: fullBackupURL)

        // 2. Locate existing Downloads directory tile (if any).
        let downloadsIndex = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)

        var originalEntryData: Data?
        let addedNewTile: Bool
        let newTile: [String: Any]

        if let idx = downloadsIndex {
            let originalTile = items[idx]
            originalEntryData = try PropertyListSerialization.data(fromPropertyList: originalTile, format: .binary, options: 0)
            addedNewTile = false
            newTile = try makeStowTile(preservingStyleFrom: originalTile)
            items[idx] = newTile
        } else {
            originalEntryData = nil
            addedNewTile = true
            newTile = try makeStowTile(preservingStyleFrom: nil)
            items.append(newTile)
        }

        let state = DockSwapMetadata(
            isActive: true,
            addedNewTile: addedNewTile,
            recentFolderPath: recentDirectory.path,
            originalEntryPlistData: originalEntryData,
            fullBackupPath: fullBackupURL.path,
            swappedEntryPlistData: try PropertyListSerialization.data(fromPropertyList: newTile, format: .binary, options: 0)
        )
        // Persist recovery information before writing preferences, so a failed state write
        // cannot leave an installed tile with no original entry to restore.
        try saveState(state)
        try backend.writePersistentOthers(items)
        restartDockHandler()
        return state
    }

    /// Restores ONLY the saved original Downloads tile (or removes the added tile), preserving any unrelated
    /// Dock changes made while Stow was active. If the user altered/removed the tile themselves, leaves the Dock untouched.
    @discardableResult
    public func disable() throws -> DockDisableOutcome {
        guard var state = loadState(), state.isActive else {
            return .alreadyInactive
        }

        var items = try backend.readPersistentOthers()
        guard let stowIdx = findTileIndex(in: items, matchingDirectoryPath: state.recentFolderPath) else {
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

        let outcome: DockDisableOutcome
        if state.addedNewTile {
            items.remove(at: stowIdx)
            outcome = .removedAddedTile
        } else if let data = state.originalEntryPlistData,
                  let restoredTile = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            items[stowIdx] = restoredTile
            outcome = .restoredOriginal
        } else {
            items.remove(at: stowIdx)
            outcome = .removedAddedTile
        }

        try backend.writePersistentOthers(items)
        state.isActive = false
        try saveState(state)
        restartDockHandler()
        return outcome
    }

    // MARK: - Tile Helpers

    private func makeStowTile(preservingStyleFrom existing: [String: Any]?) throws -> [String: Any] {
        var tile = existing ?? [:]
        tile["tile-type"] = "directory-tile"

        var tileData = (tile["tile-data"] as? [String: Any]) ?? [:]
        let recentURL = recentDirectory.standardizedFileURL
        let urlString = recentURL.absoluteString.hasSuffix("/") ? recentURL.absoluteString : recentURL.absoluteString + "/"
        tileData["file-data"] = [
            "_CFURLString": urlString,
            "_CFURLStringType": 15
        ]
        guard let bookmark = bookmarkBuilder(recentURL) else { throw DockStackError.bookmarkCreationFailed(recentURL.path) }
        tileData["book"] = bookmark
        tileData["file-label"] = "Recent Downloads"
        // Preserve existing arrangement/displayas/showas; fallback to Date Added (2), Stack (1), Fan/Automatic (0/1).
        if tileData["arrangement"] == nil {
            tileData["arrangement"] = 2 // Date Added
        }
        if tileData["displayas"] == nil {
            tileData["displayas"] = 1 // Stack
        }
        if tileData["showas"] == nil {
            tileData["showas"] = 1 // Fan
        }
        tile["tile-data"] = tileData
        return tile
    }

    private func findTileIndex(in items: [[String: Any]], matchingDirectoryPath targetPath: String) -> Int? {
        let canonicalTarget = canonicalDirPath(URL(fileURLWithPath: targetPath))
        return items.firstIndex { item in
            guard (item["tile-type"] as? String) == "directory-tile",
                  let tileData = item["tile-data"] as? [String: Any] else {
                return false
            }
            if let fileData = tileData["file-data"] as? [String: Any],
               let rawString = fileData["_CFURLString"] as? String {
                let url = URL(string: rawString) ?? URL(fileURLWithPath: rawString)
                if canonicalDirPath(url) == canonicalTarget { return true }
            }
            // Fall back to the bookmark: Dock may rewrite or drop the
            // path string, but the resolved bookmark still identifies
            // the folder the tile points at.
            if let book = tileData["book"] as? Data {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: book, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
                   canonicalDirPath(resolved) == canonicalTarget {
                    return true
                }
            }
            return false
        }
    }

    /// Tile identity for restore: everything must match EXCEPT the
    /// bookmark bytes, which the Dock may regenerate on its own. Any
    /// real change (label, path, arrangement, display style) still
    /// counts as user-modified and is left untouched.
    private func isSameTile(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        canonicalTile(lhs).isEqual(canonicalTile(rhs))
    }

    private func canonicalTile(_ tile: [String: Any]) -> NSDictionary {
        var copy = tile
        if var tileData = copy["tile-data"] as? [String: Any] {
            tileData.removeValue(forKey: "book")
            copy["tile-data"] = tileData
        }
        return NSDictionary(dictionary: copy)
    }

    private func canonicalDirPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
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
