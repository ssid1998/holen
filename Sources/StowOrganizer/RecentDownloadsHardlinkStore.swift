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
/// inside `recentDirectory` for Apple's Dock pop-up. Trims older links without touching originals.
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
        self.cachedEntries = Self.loadEntries(from: indexFileURL)
    }

    public func entries() -> [RecentHardlinkEntry] {
        cachedEntries
    }

    /// Creates a 0-byte APFS hardlink to `originalURL` in `recentDirectory` and trims oldest beyond `maxItems`.
    @discardableResult
    public func add(originalURL: URL, addedAt: Date = Date()) throws -> RecentHardlinkEntry {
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

        let baseName = originalURL.lastPathComponent
        var createdLinkURL: URL?
        for attempt in 1...maxCollisionAttempts {
            let name = ExclusiveMover.candidateFileName(baseName: baseName, attempt: attempt)
            let candidate = recentDirectory.appendingPathComponent(name)
            if Darwin.link(originalURL.path, candidate.path) == 0 {
                createdLinkURL = candidate
                break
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

        guard let linkURL = createdLinkURL else {
            throw RecentStoreError.tooManyCollisions
        }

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
        let canonical = originalURL.standardizedFileURL.resolvingSymlinksInPath().path
        var changed = false
        cachedEntries.removeAll { entry in
            let entryCanonical = URL(fileURLWithPath: entry.originalPath)
                .standardizedFileURL.resolvingSymlinksInPath().path
            if entry.originalPath == originalURL.path || entryCanonical == canonical {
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

    /// Removes stale entries whose original file or hardlink no longer exists or no longer shares the same inode.
    public func reconcile() {
        var changed = false
        cachedEntries.removeAll { entry in
            guard let (origFP, _) = try? FileFingerprint.inspect(URL(fileURLWithPath: entry.originalPath)),
                  let (linkFP, _) = try? FileFingerprint.inspect(URL(fileURLWithPath: entry.linkPath)),
                  origFP.volumeID == linkFP.volumeID,
                  origFP.inode == linkFP.inode else {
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

    private func trimExcessLocked() {
        while cachedEntries.count > maxItems {
            let oldest = cachedEntries.removeLast()
            _ = Darwin.unlink(oldest.linkPath)
        }
    }

    private func saveEntries() throws {
        try FileManager.default.createDirectory(
            at: indexFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cachedEntries)
        try data.write(to: indexFileURL, options: .atomic)
    }

    private static func loadEntries(from url: URL) -> [RecentHardlinkEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RecentHardlinkEntry].self, from: data)) ?? []
    }
}
