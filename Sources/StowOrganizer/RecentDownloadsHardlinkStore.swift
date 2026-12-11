import Darwin
import Foundation

public struct RecentHardlinkEntry: Codable, Equatable, Sendable {
    public let originalPath: String
    public let linkPath: String
    public let fingerprint: FileFingerprint
    public let addedAt: Date
}

public enum RecentStoreError: LocalizedError, Equatable {
    case originalNotRegularFile
    case crossVolumeUnsupported
    case linkFailed(code: Int32, message: String)
    case tooManyCollisions

    public var errorDescription: String? {
        switch self {
        case .originalNotRegularFile: "Recent item must be a regular file"
        case .crossVolumeUnsupported: "APFS hardlinks require the same volume"
        case .linkFailed(let code, let message): "Hardlink failed (\(code)): \(message)"
        case .tooManyCollisions: "Too many filename collisions in Recent folder"
        }
    }
}

/// Maintains up to `maxItems` (default 30) newest sorted files as 0-byte APFS hardlinks
/// inside `recentDirectory` for Apple's Dock pop-up.
/// Trims older links and prunes orphaned hardlinks (`st_nlink == 1` or missing originals)
/// so deleted files' bytes are never kept alive on disk.
public actor RecentDownloadsHardlinkStore {
    public let recentDirectory: URL
    public let indexFileURL: URL
    public let maxItems: Int

    private var cachedEntries: [RecentHardlinkEntry] = []
    private let maxCollisionAttempts = 1000

    public init(
        recentDirectory: URL,
        indexFileURL: URL,
        maxItems: Int = 30
    ) {
        self.recentDirectory = recentDirectory
        self.indexFileURL = indexFileURL
        self.maxItems = max(1, maxItems)
        var loaded = Self.loadEntries(from: indexFileURL)
        _ = Self.performReconcile(
            entries: &loaded,
            recentDirectory: recentDirectory,
            indexFileURL: indexFileURL,
            maxCollisionAttempts: maxCollisionAttempts,
            trackedDestinationPaths: nil
        )
        self.cachedEntries = loaded
    }

    public func entries() -> [RecentHardlinkEntry] {
        cachedEntries
    }

    /// Creates a 0-byte APFS hardlink to `originalURL` in `recentDirectory` and trims oldest beyond `maxItems`.
    @discardableResult
    public func add(originalURL: URL, addedAt: Date = Date()) throws -> RecentHardlinkEntry {
        _ = reconcileLocked(trackedDestinationPaths: nil)

        let (fp, st) = try FileFingerprint.inspect(originalURL)
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw RecentStoreError.originalNotRegularFile
        }

        let fm = FileManager.default
        try fm.createDirectory(at: recentDirectory, withIntermediateDirectories: true)

        // If already tracked by path or inode, remove old hardlink first so it moves to the front cleanly.
        if let existingIndex = cachedEntries.firstIndex(where: {
            $0.originalPath == originalURL.path ||
            ($0.fingerprint.volumeID == fp.volumeID && $0.fingerprint.inode == fp.inode)
        }) {
            let existing = cachedEntries.remove(at: existingIndex)
            _ = Darwin.unlink(existing.linkPath)
        }

        let linkURL = try createHardlink(to: originalURL)

        let entry = RecentHardlinkEntry(
            originalPath: originalURL.path,
            linkPath: linkURL.path,
            fingerprint: fp,
            addedAt: addedAt
        )
        cachedEntries.insert(entry, at: 0)
        cachedEntries.sort { $0.addedAt > $1.addedAt }

        trimExcessLocked()
        try saveEntries()
        return entry
    }

    /// Removes the hardlink for `originalURL` from `recentDirectory` without affecting `originalURL`.
    public func remove(originalURL: URL) {
        let canonical = Self.canonicalPath(originalURL)
        var changed = false
        cachedEntries.removeAll { entry in
            if entry.originalPath == originalURL.path || Self.canonicalPath(URL(fileURLWithPath: entry.originalPath)) == canonical {
                _ = Darwin.unlink(entry.linkPath)
                changed = true
                return true
            }
            return false
        }
        if changed {
            try? saveEntries()
        }
    }

    /// Reconciles tracked entries and `recentDirectory` against disk state:
    /// - Prunes entries whose sorted original was deleted, trashed, or removed from `trackedDestinationPaths`.
    /// - Relinks entries when a safe-save replaced the original at the same path with a new inode.
    /// - Unlinks any orphaned regular file inside `recentDirectory` whose link count dropped to `st_nlink == 1`.
    @discardableResult
    public func reconcile(trackedDestinationPaths: Set<String>? = nil) -> Int {
        reconcileLocked(trackedDestinationPaths: trackedDestinationPaths)
    }

    /// Rebuilds the recent links from completed entries in `UndoJournal`.
    @discardableResult
    public func rebuild(from journal: UndoJournal) async throws -> Int {
        let completed = try await journal.entries()
            .filter { $0.status == .completed && $0.destinationURL != nil }
            .sorted { $0.timestamp > $1.timestamp }

        let activePaths = Set(completed.compactMap { $0.destinationURL }.map { Self.canonicalPath($0) })
        _ = reconcileLocked(trackedDestinationPaths: activePaths)

        var addedCount = 0
        for entry in completed.prefix(maxItems).reversed() {
            guard let dest = entry.destinationURL,
                  FileManager.default.fileExists(atPath: dest.path) else {
                continue
            }
            let alreadyLinked = cachedEntries.contains {
                Self.canonicalPath(URL(fileURLWithPath: $0.originalPath)) == Self.canonicalPath(dest)
            }
            if !alreadyLinked, (try? add(originalURL: dest, addedAt: entry.timestamp)) != nil {
                addedCount += 1
            }
        }
        _ = reconcileLocked(trackedDestinationPaths: activePaths)
        return addedCount
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func reconcileLocked(trackedDestinationPaths: Set<String>?) -> Int {
        Self.performReconcile(
            entries: &cachedEntries,
            recentDirectory: recentDirectory,
            indexFileURL: indexFileURL,
            maxCollisionAttempts: maxCollisionAttempts,
            trackedDestinationPaths: trackedDestinationPaths
        )
    }

    @discardableResult
    private static func performReconcile(
        entries: inout [RecentHardlinkEntry],
        recentDirectory: URL,
        indexFileURL: URL,
        maxCollisionAttempts: Int,
        trackedDestinationPaths: Set<String>?
    ) -> Int {
        let canonicalTracked: Set<String>? = trackedDestinationPaths.map { paths in
            Set(paths.map { canonicalPath(URL(fileURLWithPath: $0)) })
        }

        var prunedOrUpdated = 0
        var changed = false
        var updatedEntries: [RecentHardlinkEntry] = []

        for entry in entries {
            let origURL = URL(fileURLWithPath: entry.originalPath)
            let linkURL = URL(fileURLWithPath: entry.linkPath)

            if let canonicalTracked,
               !canonicalTracked.contains(canonicalPath(origURL)) {
                _ = Darwin.unlink(entry.linkPath)
                prunedOrUpdated += 1
                changed = true
                continue
            }

            guard let (linkFP, linkStat) = try? FileFingerprint.inspect(linkURL) else {
                prunedOrUpdated += 1
                changed = true
                continue
            }

            guard let (origFP, origStat) = try? FileFingerprint.inspect(origURL),
                  (origStat.st_mode & S_IFMT) == S_IFREG else {
                // Sorted original was deleted or moved away; unlink our hardlink so disk bytes are freed.
                _ = Darwin.unlink(entry.linkPath)
                prunedOrUpdated += 1
                changed = true
                continue
            }

            if origFP.volumeID == linkFP.volumeID && origFP.inode == linkFP.inode {
                if linkStat.st_nlink <= 1 {
                    // Safety invariant: a valid hardlink must have >= 2 links (original + recent link).
                    _ = Darwin.unlink(entry.linkPath)
                    prunedOrUpdated += 1
                    changed = true
                    continue
                }
                updatedEntries.append(entry)
            } else {
                // Original at the same path was replaced (e.g., app safe-save): drop old inode link and relink.
                _ = Darwin.unlink(entry.linkPath)
                changed = true
                prunedOrUpdated += 1
                if let newLinkURL = try? createHardlink(
                    to: origURL,
                    in: recentDirectory,
                    maxCollisionAttempts: maxCollisionAttempts
                ) {
                    updatedEntries.append(RecentHardlinkEntry(
                        originalPath: entry.originalPath,
                        linkPath: newLinkURL.path,
                        fingerprint: origFP,
                        addedAt: entry.addedAt
                    ))
                }
            }
        }

        entries = updatedEntries

        // Also sweep any untracked orphan hardlink files sitting inside recentDirectory with st_nlink == 1.
        let trackedLinkPaths = Set(entries.map { canonicalPath(URL(fileURLWithPath: $0.linkPath)) })
        if let children = try? FileManager.default.contentsOfDirectory(
            at: recentDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for child in children {
                let childCanonical = canonicalPath(child)
                guard !trackedLinkPaths.contains(childCanonical) else { continue }
                var st = Darwin.stat()
                if lstat(child.path, &st) == 0,
                   (st.st_mode & S_IFMT) == S_IFREG,
                   st.st_nlink <= 1 {
                    _ = Darwin.unlink(child.path)
                    prunedOrUpdated += 1
                    changed = true
                }
            }
        }

        if changed {
            try? writeEntries(entries, to: indexFileURL)
        }
        return prunedOrUpdated
    }

    private func createHardlink(to originalURL: URL) throws -> URL {
        try Self.createHardlink(
            to: originalURL,
            in: recentDirectory,
            maxCollisionAttempts: maxCollisionAttempts
        )
    }

    private static func createHardlink(
        to originalURL: URL,
        in recentDirectory: URL,
        maxCollisionAttempts: Int
    ) throws -> URL {
        let baseName = originalURL.lastPathComponent
        for attempt in 1...maxCollisionAttempts {
            let name = ExclusiveMover.candidateFileName(baseName: baseName, attempt: attempt)
            let candidate = recentDirectory.appendingPathComponent(name)
            if Darwin.link(originalURL.path, candidate.path) == 0 {
                return candidate
            }
            let err = errno
            if err == EEXIST {
                continue
            }
            if err == EXDEV {
                throw RecentStoreError.crossVolumeUnsupported
            }
            throw RecentStoreError.linkFailed(code: err, message: String(cString: strerror(err)))
        }
        throw RecentStoreError.tooManyCollisions
    }

    private func trimExcessLocked() {
        while cachedEntries.count > maxItems {
            let oldest = cachedEntries.removeLast()
            _ = Darwin.unlink(oldest.linkPath)
        }
    }

    private func saveEntries() throws {
        try Self.writeEntries(cachedEntries, to: indexFileURL)
    }

    private static func writeEntries(_ entries: [RecentHardlinkEntry], to indexFileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: indexFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: indexFileURL, options: .atomic)
    }

    private static func loadEntries(from url: URL) -> [RecentHardlinkEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RecentHardlinkEntry].self, from: data)) ?? []
    }

    private static func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}
