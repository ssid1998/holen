import Darwin
import Foundation

public struct RecentHardlinkEntry: Codable, Equatable, Sendable {
    public let originalPath: String
    public let linkPath: String
    public let fingerprint: FileFingerprint
    public let addedAt: Date

    public init(originalPath: String, linkPath: String, fingerprint: FileFingerprint, addedAt: Date) {
        self.originalPath = originalPath
        self.linkPath = linkPath
        self.fingerprint = fingerprint
        self.addedAt = addedAt
    }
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
/// Retires older links to Trash so concurrent changes cannot silently delete their data.
public actor RecentDownloadsHardlinkStore {
    public let recentDirectory: URL
    public let indexFileURL: URL
    public let maxItems: Int

    private var cachedEntries: [RecentHardlinkEntry] = []
    private var changeHandler: (@Sendable () -> Void)?
    private let maxCollisionAttempts = 1000
    private let retireItem: @Sendable (URL) throws -> Void

    public init(
        recentDirectory: URL,
        indexFileURL: URL,
        maxItems: Int = 30,
        retireItem: @escaping @Sendable (URL) throws -> Void = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.recentDirectory = recentDirectory
        self.indexFileURL = indexFileURL
        self.maxItems = max(1, maxItems)
        self.retireItem = retireItem
        var loaded = Self.loadEntries(from: indexFileURL)
        _ = Self.performReconcile(
            entries: &loaded,
            recentDirectory: recentDirectory,
            indexFileURL: indexFileURL,
            maxCollisionAttempts: maxCollisionAttempts,
            trackedDestinationPaths: nil,
            retireItem: retireItem
        )
        self.cachedEntries = loaded
    }

    /// Called after the Recent contents change (add / remove /
    /// reconcile prune), so listeners such as the Dock folder icon
    /// can refresh. Not called when a mutation changes nothing.
    public func setChangeHandler(_ handler: @Sendable @escaping () -> Void) {
        changeHandler = handler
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

        // Adding a link that already lives in the Recent folder (e.g. a
        // recovery pass over an adopted orphan) returns its entry as-is
        // instead of retiring the very file being added.
        let canonicalRecent = recentDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        if originalURL.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path == canonicalRecent,
           let existing = cachedEntries.first(where: { $0.fingerprint.volumeID == fp.volumeID && $0.fingerprint.inode == fp.inode }) {
            return existing
        }

        // A failed retirement leaves the old entry in place; never unlink a potentially last copy.
        // A link that no longer points at the tracked inode (deleted and
        // replaced by something else) is stale: forget the entry without
        // touching the unknown file, then link under a fresh name below.
        if let index = cachedEntries.firstIndex(where: {
            $0.originalPath == originalURL.path ||
            ($0.fingerprint.volumeID == fp.volumeID && $0.fingerprint.inode == fp.inode)
        }) {
            let existing = cachedEntries[index]
            let linkURL = URL(fileURLWithPath: existing.linkPath)
            let linkMatches = (try? FileFingerprint.inspect(linkURL).fingerprint).map {
                $0.volumeID == existing.fingerprint.volumeID && $0.inode == existing.fingerprint.inode
            } ?? false
            if linkMatches {
                try Self.retire(existing, in: recentDirectory, using: retireItem)
            }
            cachedEntries.remove(at: index)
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
        changeHandler?()
        return entry
    }

    /// Removes the hardlink for `originalURL` from `recentDirectory` without affecting `originalURL`.
    public func remove(originalURL: URL) {
        let canonical = Self.canonicalPath(originalURL)
        var changed = false
        cachedEntries.removeAll { entry in
            guard entry.originalPath == originalURL.path || Self.canonicalPath(URL(fileURLWithPath: entry.originalPath)) == canonical else { return false }
            do {
                try Self.retire(entry, in: recentDirectory, using: retireItem)
                changed = true
                return true
            } catch { return false }
        }
        if changed {
            try? saveEntries()
            changeHandler?()
        }
    }

    /// Reconciles tracked entries and `recentDirectory` against disk state:
    /// - Prunes entries whose sorted original was deleted, trashed, or removed from `trackedDestinationPaths`.
    /// - Relinks entries when a safe-save replaced the original at the same path with a new inode.
    /// - Preserves last copies and untracked files pending safe Trash handling.
    @discardableResult
    public func reconcile(trackedDestinationPaths: Set<String>? = nil) -> Int {
        let changed = reconcileLocked(trackedDestinationPaths: trackedDestinationPaths)
        if changed > 0 { changeHandler?() }
        return changed
    }

    /// Rebuilds any missing recent links for completed journal entries.
    /// Existing valid entries (including direct downloads that were
    /// never journaled) are preserved: this only adds what's missing
    /// after a stale-entry reconcile, it never prunes to the journal set.
    @discardableResult
    public func rebuild(from journal: UndoJournal) async throws -> Int {
        let completed = try await journal.entries()
            .filter { $0.status == .completed && $0.destinationURL != nil }
            .sorted { $0.timestamp > $1.timestamp }

        return ensureLinked(completed.compactMap { entry in
            entry.destinationURL.map { (originalURL: $0, addedAt: entry.timestamp) }
        })
    }

    /// Ensures every given file that still exists has a Recent link,
    /// newest first, capped at `maxItems`. Links an earlier pass already
    /// created (even orphaned by a lost index) are adopted, not duplicated.
    @discardableResult
    public func ensureLinked(_ items: [(originalURL: URL, addedAt: Date)]) -> Int {
        _ = reconcileLocked(trackedDestinationPaths: nil)
        let newest = items.enumerated()
            .sorted { lhs, rhs in
                lhs.element.addedAt != rhs.element.addedAt
                    ? lhs.element.addedAt > rhs.element.addedAt
                    : lhs.offset < rhs.offset
            }
            .prefix(maxItems)
        var addedCount = 0
        for item in newest {
            let url = item.element.originalURL
            guard FileManager.default.fileExists(atPath: url.path), !isAlreadyLinked(url) else { continue }
            if (try? add(originalURL: url, addedAt: item.element.addedAt)) != nil {
                addedCount += 1
            }
        }
        return addedCount
    }

    private func isAlreadyLinked(_ url: URL) -> Bool {
        guard let fp = try? FileFingerprint.inspect(url).fingerprint else { return false }
        return cachedEntries.contains { entry in
            if entry.fingerprint.volumeID == fp.volumeID, entry.fingerprint.inode == fp.inode {
                return true
            }
            guard Self.canonicalPath(URL(fileURLWithPath: entry.originalPath)) == Self.canonicalPath(url) else {
                return false
            }
            return (try? FileFingerprint.inspect(URL(fileURLWithPath: entry.linkPath)).fingerprint) == fp
        }
    }

    // MARK: - Internal Helpers

    @discardableResult
    private func reconcileLocked(trackedDestinationPaths: Set<String>?) -> Int {
        Self.performReconcile(
            entries: &cachedEntries,
            recentDirectory: recentDirectory,
            indexFileURL: indexFileURL,
            maxCollisionAttempts: maxCollisionAttempts,
            trackedDestinationPaths: trackedDestinationPaths,
            retireItem: retireItem
        )
    }

    @discardableResult
    private static func performReconcile(
        entries: inout [RecentHardlinkEntry],
        recentDirectory: URL,
        indexFileURL: URL,
        maxCollisionAttempts: Int,
        trackedDestinationPaths: Set<String>?,
        retireItem: @Sendable (URL) throws -> Void
    ) -> Int {
        let canonicalTracked: Set<String>? = trackedDestinationPaths.map { paths in
            Set(paths.map { canonicalPath(URL(fileURLWithPath: $0)) })
        }

        var prunedOrUpdated = 0
        var changed = false
        var updatedEntries: [RecentHardlinkEntry] = []

        for entry in entries {
            let original = URL(fileURLWithPath: entry.originalPath)
            let recent = URL(fileURLWithPath: entry.linkPath)
            guard let (linkFP, _) = try? FileFingerprint.inspect(recent) else {
                prunedOrUpdated += 1
                changed = true
                continue
            }
            // The tracked link was replaced by something else: forget
            // the stale entry without touching the unknown file. A later
            // ensure pass can link the original again under a new name.
            guard linkFP.volumeID == entry.fingerprint.volumeID, linkFP.inode == entry.fingerprint.inode else {
                prunedOrUpdated += 1
                changed = true
                continue
            }
            let current = try? FileFingerprint.inspect(original)
            let isTracked = canonicalTracked.map { $0.contains(canonicalPath(original)) } ?? true
            let matches = current.map {
                ($0.stat.st_mode & S_IFMT) == S_IFREG && $0.fingerprint.volumeID == linkFP.volumeID && $0.fingerprint.inode == linkFP.inode
            } ?? false
            if matches && isTracked {
                updatedEntries.append(entry)
                continue
            }

            // Moving to Trash retains the bytes even if another process removes the
            // original between inspection and retirement. On failure, keep the index.
            do { try retire(entry, in: recentDirectory, using: retireItem) } catch {
                updatedEntries.append(entry)
                continue
            }
            changed = true
            prunedOrUpdated += 1
            if isTracked, let (replacement, stat) = current,
               (stat.st_mode & S_IFMT) == S_IFREG,
               let newLink = try? createHardlink(to: original, in: recentDirectory, maxCollisionAttempts: maxCollisionAttempts) {
                updatedEntries.append(RecentHardlinkEntry(originalPath: entry.originalPath, linkPath: newLink.path, fingerprint: replacement, addedAt: entry.addedAt))
            }
        }

        entries = updatedEntries

        // Untracked files can be the only remaining copy; leave them untouched.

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
                // An orphaned link to the same file (e.g. the index was
                // lost after the link was created) is adopted as-is
                // instead of leaving a suffixed duplicate beside it.
                if let originalFP = try? FileFingerprint.inspect(originalURL).fingerprint,
                   let candidateFP = try? FileFingerprint.inspect(candidate).fingerprint,
                   originalFP.volumeID == candidateFP.volumeID, originalFP.inode == candidateFP.inode {
                    return candidate
                }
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
            let index = cachedEntries.count - 1
            do {
                try Self.retire(cachedEntries[index], in: recentDirectory, using: retireItem)
                cachedEntries.remove(at: index)
            } catch { break }
        }
    }

    private static func retire(_ entry: RecentHardlinkEntry, in directory: URL, using action: @Sendable (URL) throws -> Void) throws {
        let url = URL(fileURLWithPath: entry.linkPath).standardizedFileURL
        guard url.deletingLastPathComponent().resolvingSymlinksInPath() == directory.standardizedFileURL.resolvingSymlinksInPath() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let (fingerprint, stat) = try FileFingerprint.inspect(url)
        guard (stat.st_mode & S_IFMT) == S_IFREG,
              fingerprint.volumeID == entry.fingerprint.volumeID,
              fingerprint.inode == entry.fingerprint.inode else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try action(url)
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
