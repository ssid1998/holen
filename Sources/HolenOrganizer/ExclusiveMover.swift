import Darwin
import Foundation

public enum MoverError: LocalizedError, Equatable {
    case sourceNotRegularFile
    case destinationNotDirectory(URL)
    case crossVolumeUnsupported
    case tooManyCollisions(URL)
    case sourceChanged(String)
    case destinationChanged(String)
    case torrentStagingExcluded(URL)
    case renameFailed(code: Int32, message: String)
    case invalidDesiredFileName(String)

    public var errorDescription: String? {
        switch self {
        case .sourceNotRegularFile: "Source is not a regular file"
        case .destinationNotDirectory(let url): "Destination exists and is not a folder: \(url.lastPathComponent)"
        case .crossVolumeUnsupported: "Cannot move across volumes in v1"
        case .tooManyCollisions(let url): "Too many filename collisions for \(url.lastPathComponent)"
        case .sourceChanged(let detail): "Source changed during move: \(detail)"
        case .destinationChanged(let detail): "Destination folder changed during move: \(detail)"
        case .torrentStagingExcluded(let url): "Refused to touch active torrent staging item: \(url.lastPathComponent)"
        case .renameFailed(let code, let message): "Move failed (\(code)): \(message)"
        case .invalidDesiredFileName(let name): "Invalid destination filename: \(name)"
        }
    }
}

public enum RestoreError: LocalizedError, Equatable {
    case entryNotFound(UUID)
    case entryNotRestorable(UndoJournalEntry.Status)
    case destinationMissing(String)
    case fileModifiedOrReplaced(String)
    case tooManyCollisions
    case renameFailed(code: Int32, message: String)
    /// Legacy journal entries recorded no original folder, so there is no
    /// safe restore destination. Restore fails closed and moves nothing.
    case originalFolderNotRecorded

    public var errorDescription: String? {
        switch self {
        case .entryNotFound: "Undo entry not found"
        case .entryNotRestorable(let status): "Entry cannot be restored (status: \(status.rawValue))"
        case .destinationMissing(let path): "File is no longer at \(path)"
        case .fileModifiedOrReplaced(let path): "File at \(path) was modified or replaced since Holen moved it"
        case .tooManyCollisions: "Too many filename collisions while restoring"
        case .renameFailed(let code, let message): "Restore failed (\(code)): \(message)"
        case .originalFolderNotRecorded:
            "This older undo entry does not record the original folder, so Holen cannot restore it safely. The file has not been moved."
        }
    }
}

public struct MoveResult: Equatable, Sendable {
    public let entryID: UUID
    public let sourceURL: URL
    public let destinationURL: URL
    public let fingerprint: FileFingerprint
    public let collided: Bool
}

public enum MoveOutcome: Equatable, Sendable {
    case moved(MoveResult)
    case requiresFolderApproval(folder: URL)
}

public struct RestoreResult: Equatable, Sendable {
    public let entryID: UUID
    public let fromURL: URL
    public let restoredURL: URL
    public let fingerprint: FileFingerprint
    public let collided: Bool
}

/// Atomic, non-overwriting file mover using `renameatx_np(..., RENAME_EXCL)` and an append-only `UndoJournal`.
public actor ExclusiveMover {
    public let journal: UndoJournal
    public let safetyGate: SafetyGate?
    public let recentStore: RecentDownloadsHardlinkStore?

    struct FolderIdentity: Codable, Equatable, Sendable {
        let volumeID: UInt64
        let inode: UInt64
        let volumeUUID: String?

        init(volumeID: UInt64, inode: UInt64, volumeUUID: String? = nil) {
            self.volumeID = volumeID
            self.inode = inode
            self.volumeUUID = volumeUUID
        }

        /// Reboot-safe match: APFS reassigns `st_dev` (`volumeID`) across
        /// restarts, so prefer `volumeUUID + inode` when available and fall
        /// back to `inode` for legacy entries saved before `volumeUUID`.
        func matchesPersisted(_ current: FolderIdentity) -> Bool {
            if self.volumeID == current.volumeID && self.inode == current.inode {
                return true
            }
            guard self.inode == current.inode else { return false }
            if let savedUUID = self.volumeUUID, let currentUUID = current.volumeUUID {
                return savedUUID == currentUUID
            }
            return true
        }
    }
    private var approvedExistingFolders: [String: FolderIdentity] = [:]
    private let approvalsURL: URL
    private let maxCollisionAttempts = 1000
    // Test seam for simulating a writer immediately after the atomic rename.
    private var afterMoveRename: (@Sendable (URL, URL) -> Void)?
    private var beforeMoveRename: (@Sendable (URL) -> Void)?
    private var beforeFolderPublish: (@Sendable (URL) -> Void)?

    func setBeforeFolderPublishForTesting(_ hook: @escaping @Sendable (URL) -> Void) {
        beforeFolderPublish = hook
    }

    func setAfterMoveRenameForTesting(_ hook: @escaping @Sendable (URL, URL) -> Void) {
        afterMoveRename = hook
    }

    func setBeforeMoveRenameForTesting(_ hook: @escaping @Sendable (URL) -> Void) {
        beforeMoveRename = hook
    }

    public init(
        journal: UndoJournal,
        safetyGate: SafetyGate? = nil,
        recentStore: RecentDownloadsHardlinkStore? = nil,
        approvedExistingFolders: Set<URL> = []
    ) {
        self.journal = journal
        self.safetyGate = safetyGate
        self.recentStore = recentStore
        let url = journal.fileURL.deletingLastPathComponent().appendingPathComponent("approved-folders.json")
        self.approvalsURL = url
        self.approvedExistingFolders = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: FolderIdentity].self, from: $0) } ?? [:]
        for folder in approvedExistingFolders {
            if let identity = Self.folderIdentity(folder) {
                self.approvedExistingFolders[Self.canonicalFolderPath(folder)] = identity
            }
        }
    }

    /// Persists approval for this specific folder identity; failed writes grant no approval.
    @discardableResult
    public func approveExistingFolder(_ folderURL: URL) -> Bool {
        guard let identity = Self.folderIdentity(folderURL) else { return false }
        return persistApproval(folderURL, identity)
    }

    func approvePreviewFolder(_ folder: URL, identity: FolderIdentity) {
        guard Self.folderIdentity(folder) == identity else { return }
        _ = persistApproval(folder, identity)
    }

    /// Approves only the folder identities presented during setup, in one write.
    func approveReviewedFolders(_ folders: [URL: FolderIdentity]) throws {
        guard !folders.isEmpty else { return }
        var updated = approvedExistingFolders
        for (folder, identity) in folders {
            guard Self.folderIdentity(folder) == identity else { throw CocoaError(.fileWriteFileExists) }
            updated[Self.canonicalFolderPath(folder)] = identity
        }
        try JSONEncoder().encode(updated).write(to: approvalsURL, options: .atomic)
        approvedExistingFolders = updated
    }

    private func persistApproval(_ folderURL: URL, _ identity: FolderIdentity) -> Bool {
        var updated = approvedExistingFolders
        updated[Self.canonicalFolderPath(folderURL)] = identity
        do {
            try FileManager.default.createDirectory(at: approvalsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: approvalsURL, options: .atomic)
            approvedExistingFolders = updated
            return true
        } catch { return false }
    }

    public func isExistingFolderApproved(_ folderURL: URL) -> Bool {
        guard let current = Self.folderIdentity(folderURL),
              let saved = approvedExistingFolders[Self.canonicalFolderPath(folderURL)] else { return false }
        return saved.matchesPersisted(current)
    }

    static func folderIdentity(_ url: URL) -> FolderIdentity? {
        guard let (fingerprint, stat) = try? FileFingerprint.inspect(url),
              (stat.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return FolderIdentity(volumeID: fingerprint.volumeID, inode: fingerprint.inode, volumeUUID: uuid)
    }

    /// Moves `sourceURL` into `destinationDirectory` exclusively without ever overwriting existing files.
    /// Existing subfolders created outside Holen require approval before Holen adds files to them.
    public func move(
        sourceURL: URL,
        toDirectory destinationDirectory: URL,
        batchID: UUID = UUID(),
        reason: String,
        sourceApp: String? = nil,
        tag: String? = nil,
        expectedFingerprint: FileFingerprint? = nil,
        desiredFileName: String? = nil,
        whyLine: String? = nil
    ) async throws -> MoveOutcome {
        if TorrentStagingGuard.isExcludedFromOrganization(sourceURL) {
            throw MoverError.torrentStagingExcluded(sourceURL)
        }
        if TorrentStagingGuard.isTorrentStagingPath(destinationDirectory) {
            throw MoverError.torrentStagingExcluded(destinationDirectory)
        }
        if let safetyGate {
            if await safetyGate.isInTorrentStagingDirectory(sourceURL) {
                throw MoverError.torrentStagingExcluded(sourceURL)
            }
            if await safetyGate.isInTorrentStagingDirectory(destinationDirectory) {
                throw MoverError.torrentStagingExcluded(destinationDirectory)
            }
        }

        let (sourceFP, sourceStat) = try FileFingerprint.inspect(sourceURL)
        guard (sourceStat.st_mode & S_IFMT) == S_IFREG else {
            throw MoverError.sourceNotRegularFile
        }
        if let expectedFingerprint, sourceFP != expectedFingerprint {
            throw MoverError.sourceChanged("left at \(sourceURL.path)")
        }

        // An unreadable undo journal must stop the operation before creating folders.
        _ = try await journal.entries()
        let root = sourceURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let name = destinationDirectory.lastPathComponent
        guard destinationDirectory.isFileURL, sourceURL.isFileURL,
              !name.hasPrefix("."), !name.utf8.contains(0),
              Layer1Classifier.sanitizeFolderName(name) == name,
              Self.canonicalFolderPath(destinationDirectory.deletingLastPathComponent()) == Self.canonicalFolderPath(root),
              let rootIdentity = Self.folderIdentity(root) else {
            throw MoverError.destinationNotDirectory(destinationDirectory)
        }
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { throw MoverError.destinationChanged(root.path) }
        defer { close(rootFD) }
        var rootStat = Darwin.stat()
        guard fstat(rootFD, &rootStat) == 0,
              UInt64(rootStat.st_dev) == rootIdentity.volumeID,
              UInt64(rootStat.st_ino) == rootIdentity.inode else {
            throw MoverError.destinationChanged(root.path)
        }

        // Publish a new folder exclusively while retaining its open handle.
        // A competing folder must never inherit our approval or marker.
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        var fd = openat(rootFD, name, flags)
        var created = false
        if fd < 0 && errno == ENOENT {
            let staging = ".holen-" + UUID().uuidString
            guard mkdirat(rootFD, staging, 0o700) == 0 else { throw MoverError.destinationChanged(name) }
            fd = openat(rootFD, staging, flags)
            guard fd >= 0 else { throw MoverError.destinationChanged(name) }
            beforeFolderPublish?(destinationDirectory)
            if renameatx_np(rootFD, staging, rootFD, name, UInt32(RENAME_EXCL)) == 0 {
                created = true
            } else {
                let code = errno
                close(fd)
                _ = unlinkat(rootFD, staging, AT_REMOVEDIR)
                guard code == EEXIST else { throw MoverError.destinationChanged(name) }
                fd = openat(rootFD, name, flags)
            }
        }
        let destinationFD = fd
        guard destinationFD >= 0 else { throw MoverError.destinationNotDirectory(destinationDirectory) }
        defer { close(destinationFD) }
        var st = Darwin.stat()
        guard fstat(destinationFD, &st) == 0 else { throw MoverError.destinationChanged(name) }
        let destinationIdentity = FolderIdentity(volumeID: UInt64(st.st_dev), inode: UInt64(st.st_ino), volumeUUID: rootIdentity.volumeUUID)
        guard Self.folderIdentity(root) == rootIdentity,
              Self.folderIdentity(destinationDirectory) == destinationIdentity else {
            throw MoverError.destinationChanged(name)
        }
        if created {
            guard fsetxattr(destinationFD, ExtendedAttributes.managedFolderKey, "1", 1, 0, 0) == 0 else {
                throw MoverError.destinationChanged("Could not mark folder")
            }
            guard persistApproval(destinationDirectory, destinationIdentity) else {
                throw MoverError.destinationChanged("Could not save folder identity")
            }
        } else if let saved = approvedExistingFolders[Self.canonicalFolderPath(destinationDirectory)],
                  saved.matchesPersisted(destinationIdentity) {
            if saved.volumeUUID == nil || saved.volumeID != destinationIdentity.volumeID {
                _ = persistApproval(destinationDirectory, destinationIdentity)
            }
        } else {
            return .requiresFolderApproval(folder: destinationDirectory)
        }
        guard sourceFP.volumeID == destinationIdentity.volumeID else {
            throw MoverError.crossVolumeUnsupported
        }

        let sourceName = sourceURL.lastPathComponent
        let desiredName: String
        if let desiredFileName {
            guard Self.isValidDesiredFileName(desiredFileName, sourceExtension: sourceURL.pathExtension) else {
                throw MoverError.invalidDesiredFileName(desiredFileName)
            }
            desiredName = desiredFileName
        } else {
            desiredName = sourceName
        }
        let entryID = try await journal.recordIntent(
            batchID: batchID,
            sourceURL: sourceURL,
            destinationDirectory: destinationDirectory,
            desiredFileName: desiredName,
            fingerprint: sourceFP,
            reason: reason,
            sourceApp: sourceApp,
            tag: tag,
            whyLine: whyLine,
            parentVolumeID: rootIdentity.volumeID,
            parentInode: rootIdentity.inode
        )

        beforeMoveRename?(destinationDirectory)

        var lastErrorCode: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = Self.candidateFileName(baseName: desiredName, attempt: attempt)
            let candidateURL = destinationDirectory.appendingPathComponent(candidateName)
            guard Self.folderIdentity(root) == rootIdentity, Self.folderIdentity(destinationDirectory) == destinationIdentity else {
                try? await journal.recordFailed(id: entryID, error: "Destination folder changed before move")
                throw MoverError.destinationChanged("file left at \(sourceURL.path)")
            }
            guard (try? FileFingerprint.inspect(sourceURL).fingerprint) == sourceFP else {
                try? await journal.recordFailed(id: entryID, error: "Source changed before move")
                throw MoverError.sourceChanged("left at \(sourceURL.path)")
            }
            let rc = renameatx_np(rootFD, sourceName, destinationFD, candidateName, UInt32(RENAME_EXCL))
            if rc == 0 {
                afterMoveRename?(sourceURL, candidateURL)
                let folderUnchanged = Self.folderIdentity(destinationDirectory) == destinationIdentity
                guard folderUnchanged, (try? FileFingerprint.inspect(candidateURL).fingerprint) == sourceFP else {
                    let returned = renameatx_np(destinationFD, candidateName, rootFD, sourceName, UInt32(RENAME_EXCL)) == 0
                    var directoryPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                    let located = fcntl(destinationFD, F_GETPATH, &directoryPath) == 0
                    let location = returned ? sourceURL.path : (located ? URL(fileURLWithPath: String(cString: directoryPath)).appendingPathComponent(candidateName).path : "the original destination folder (which was moved)")
                    let cause = folderUnchanged ? "Source changed during move" : "Destination folder changed during move"
                    try? await journal.recordFailed(id: entryID, error: "\(cause); preserved at \(location)")
                    if !folderUnchanged { throw MoverError.destinationChanged("file preserved at \(location)") }
                    throw MoverError.sourceChanged("preserved at \(location)")
                }
                try await journal.recordDone(id: entryID, actualDestinationURL: candidateURL)
                if let recentStore {
                    _ = try? await recentStore.add(originalURL: candidateURL)
                }
                return .moved(MoveResult(
                    entryID: entryID,
                    sourceURL: sourceURL,
                    destinationURL: candidateURL,
                    fingerprint: sourceFP,
                    collided: attempt > 1
                ))
            }
            lastErrorCode = errno
            if lastErrorCode == EEXIST {
                continue
            }
            let message = String(cString: strerror(lastErrorCode))
            try? await journal.recordFailed(id: entryID, error: message)
            throw MoverError.renameFailed(code: lastErrorCode, message: message)
        }

        try? await journal.recordFailed(id: entryID, error: "Too many filename collisions")
        throw MoverError.tooManyCollisions(destinationDirectory.appendingPathComponent(desiredName))
    }

    public struct BatchRestoreResult: Sendable {
        public let batchID: UUID
        public let restored: [RestoreResult]
        public let failures: [(entryID: UUID, errorDescription: String)]
        public init(batchID: UUID, restored: [RestoreResult], failures: [(entryID: UUID, errorDescription: String)]) {
            self.batchID = batchID
            self.restored = restored
            self.failures = failures
        }
    }

    /// Atomically moves an entire folder (preserving all internal subfolders/files)
    /// into `destinationDirectory` using `renameatx_np(..., RENAME_EXCL)` with
    /// collision suffixes and durable `UndoJournal` logging. Never overwrites.
    public func moveDirectory(
        from sourceURL: URL,
        toDirectory destinationDirectory: URL,
        desiredName: String,
        expectedFingerprint: FileFingerprint,
        batchID: UUID,
        reason: String,
        whyLine: String? = nil
    ) async throws -> MoveOutcome {
        if TorrentStagingGuard.isTorrentStagingPath(sourceURL) || TorrentStagingGuard.isTorrentStagingPath(destinationDirectory) {
            throw MoverError.torrentStagingExcluded(sourceURL)
        }
        guard !desiredName.isEmpty, desiredName != ".", desiredName != "..",
              !desiredName.contains("/"), !desiredName.contains("\\"), !desiredName.contains(":"),
              !desiredName.utf8.contains(0) else {
            throw MoverError.invalidDesiredFileName(desiredName)
        }

        let fm = FileManager.default
        let sourceParent = sourceURL.deletingLastPathComponent().resolvingSymlinksInPath()
        guard let parentIdentity = Self.folderIdentity(sourceParent) else {
            throw MoverError.sourceChanged("Parent folder missing or not a plain directory")
        }

        let (currentFP, st) = try FileFingerprint.inspect(sourceURL)
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw MoverError.sourceChanged("Source is no longer a folder")
        }
        guard currentFP.inode == expectedFingerprint.inode,
              currentFP.volumeID == expectedFingerprint.volumeID else {
            throw MoverError.sourceChanged("Folder identity changed before move")
        }

        if fm.fileExists(atPath: destinationDirectory.path) {
            guard let destIdentity = Self.folderIdentity(destinationDirectory),
                  approvedExistingFolders[Self.canonicalFolderPath(destinationDirectory)]?.matchesPersisted(destIdentity) == true else {
                return .requiresFolderApproval(folder: destinationDirectory)
            }
        } else {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            _ = approveExistingFolder(destinationDirectory)
        }
        let destParentFD = open(destinationDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard destParentFD >= 0 else {
            throw MoverError.destinationNotDirectory(destinationDirectory)
        }
        defer { close(destParentFD) }

        let srcParentFD = open(sourceParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard srcParentFD >= 0 else {
            throw MoverError.sourceChanged("Parent folder could not be opened safely")
        }
        defer { close(srcParentFD) }

        var srcParentStat = Darwin.stat()
        var destParentStat = Darwin.stat()
        guard fstat(srcParentFD, &srcParentStat) == 0,
              fstat(destParentFD, &destParentStat) == 0 else {
            throw MoverError.renameFailed(code: errno, message: String(cString: strerror(errno)))
        }
        guard srcParentStat.st_dev == destParentStat.st_dev else {
            throw MoverError.crossVolumeUnsupported
        }

        let entryID = try await journal.recordIntent(
            batchID: batchID,
            sourceURL: sourceURL,
            destinationDirectory: destinationDirectory,
            desiredFileName: desiredName,
            fingerprint: currentFP,
            reason: reason,
            whyLine: whyLine,
            parentVolumeID: parentIdentity.volumeID,
            parentInode: parentIdentity.inode,
            isDirectory: true
        )

        var lastErrno: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = attempt == 1 ? desiredName : "\(desiredName) (\(attempt))"
            let candidateURL = destinationDirectory.appendingPathComponent(candidateName, isDirectory: true)
            let rc = renameatx_np(srcParentFD, sourceURL.lastPathComponent, destParentFD, candidateName, UInt32(RENAME_EXCL))
            if rc == 0 {
                try await journal.recordDone(id: entryID, actualDestinationURL: candidateURL)
                return .moved(MoveResult(
                    entryID: entryID,
                    sourceURL: sourceURL,
                    destinationURL: candidateURL,
                    fingerprint: currentFP,
                    collided: attempt > 1
                ))
            }
            lastErrno = errno
            if lastErrno == EEXIST {
                continue
            }
            try? await journal.recordFailed(id: entryID, error: String(cString: strerror(lastErrno)))
            throw MoverError.renameFailed(code: lastErrno, message: String(cString: strerror(lastErrno)))
        }

        try? await journal.recordFailed(id: entryID, error: "Too many collisions")
        throw MoverError.tooManyCollisions(destinationDirectory.appendingPathComponent(desiredName))
    }

    /// Moves a single regular file from a direct subfolder (`root/<subfolder>/<file>`)
    /// into a sibling approved folder (`root/<target>/<file>`) using atomic `RENAME_EXCL`
    /// with collision suffixes and durable `UndoJournal` logging.
    /// Never overwrites and never escapes `root`.
    public func moveFileFromSubfolder(
        sourceURL: URL,
        inRoot root: URL,
        toDirectory destinationDirectory: URL,
        batchID: UUID,
        reason: String,
        expectedFingerprint: FileFingerprint,
        whyLine: String? = nil
    ) async throws -> MoveOutcome {
        if TorrentStagingGuard.isExcludedFromOrganization(sourceURL) || TorrentStagingGuard.isTorrentStagingPath(destinationDirectory) {
            throw MoverError.torrentStagingExcluded(sourceURL)
        }
        let canonicalRoot = Self.canonicalFolderPath(root)
        let subfolder = sourceURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let destParent = destinationDirectory.deletingLastPathComponent().resolvingSymlinksInPath()
        guard Self.canonicalFolderPath(subfolder.deletingLastPathComponent()) == canonicalRoot,
              Self.canonicalFolderPath(destParent) == canonicalRoot else {
            throw MoverError.destinationNotDirectory(destinationDirectory)
        }

        let (sourceFP, sourceStat) = try FileFingerprint.inspect(sourceURL)
        guard (sourceStat.st_mode & S_IFMT) == S_IFREG else {
            throw MoverError.sourceNotRegularFile
        }
        guard sourceFP == expectedFingerprint else {
            throw MoverError.sourceChanged("left at \(sourceURL.path)")
        }

        guard let subfolderIdentity = Self.folderIdentity(subfolder) else {
            throw MoverError.sourceChanged("Source subfolder missing or not a plain directory")
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDirectory.path) {
            guard let destIdentity = Self.folderIdentity(destinationDirectory),
                  approvedExistingFolders[Self.canonicalFolderPath(destinationDirectory)]?.matchesPersisted(destIdentity) == true else {
                return .requiresFolderApproval(folder: destinationDirectory)
            }
        } else {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            _ = approveExistingFolder(destinationDirectory)
        }

        let srcFD = open(subfolder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard srcFD >= 0 else { throw MoverError.sourceChanged("Source subfolder could not be opened safely") }
        defer { close(srcFD) }

        let dstFD = open(destinationDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dstFD >= 0 else { throw MoverError.destinationNotDirectory(destinationDirectory) }
        defer { close(dstFD) }

        var srcStat = Darwin.stat()
        var dstStat = Darwin.stat()
        guard fstat(srcFD, &srcStat) == 0, fstat(dstFD, &dstStat) == 0 else {
            throw MoverError.renameFailed(code: errno, message: String(cString: strerror(errno)))
        }
        guard srcStat.st_dev == dstStat.st_dev else {
            throw MoverError.crossVolumeUnsupported
        }

        let desiredName = sourceURL.lastPathComponent
        let entryID = try await journal.recordIntent(
            batchID: batchID,
            sourceURL: sourceURL,
            destinationDirectory: destinationDirectory,
            desiredFileName: desiredName,
            fingerprint: sourceFP,
            reason: reason,
            whyLine: whyLine,
            parentVolumeID: subfolderIdentity.volumeID,
            parentInode: subfolderIdentity.inode
        )

        var lastErrno: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = Self.candidateFileName(baseName: desiredName, attempt: attempt)
            let candidateURL = destinationDirectory.appendingPathComponent(candidateName)
            let rc = renameatx_np(srcFD, desiredName, dstFD, candidateName, UInt32(RENAME_EXCL))
            if rc == 0 {
                try await journal.recordDone(id: entryID, actualDestinationURL: candidateURL)
                return .moved(MoveResult(
                    entryID: entryID,
                    sourceURL: sourceURL,
                    destinationURL: candidateURL,
                    fingerprint: sourceFP,
                    collided: attempt > 1
                ))
            }
            lastErrno = errno
            if lastErrno == EEXIST { continue }
            try? await journal.recordFailed(id: entryID, error: String(cString: strerror(lastErrno)))
            throw MoverError.renameFailed(code: lastErrno, message: String(cString: strerror(lastErrno)))
        }

        try? await journal.recordFailed(id: entryID, error: "Too many collisions")
        throw MoverError.tooManyCollisions(destinationDirectory.appendingPathComponent(desiredName))
    }

    /// Reverses every completed move in one journal batch (the first-run
    /// onboarding sort is one batch) in reverse order, so a single
    /// "Undo sort" restores the whole group. Each file keeps the
    /// per-file safety checks of `restore(entryID:)`; a file changed
    /// since the batch is left in place and reported, never forced.
    /// The batch is read from the journal, so this also works after an
    /// app restart.
    public func restoreBatch(batchID: UUID) async -> BatchRestoreResult {
        var restored: [RestoreResult] = []
        var failures: [(entryID: UUID, errorDescription: String)] = []
        let entries = ((try? await journal.entries()) ?? [])
            .filter { $0.batchID == batchID && $0.status == .completed }
        for entry in entries.reversed() {
            if Task.isCancelled { break }
            do {
                restored.append(try await restore(entryID: entry.id))
            } catch {
                failures.append((entry.id, error.localizedDescription))
            }
        }
        return BatchRestoreResult(batchID: batchID, restored: restored, failures: failures)
    }

    /// Restores a previously moved file back to its original location if its fingerprint still matches.
    public func restore(entryID: UUID) async throws -> RestoreResult {
        try await restore(entryID: entryID, beforeRenameHook: nil)
    }

    func restore(entryID: UUID, beforeRenameHook: ((URL) -> Void)?) async throws -> RestoreResult {
        guard let entry = try await journal.entry(id: entryID) else {
            throw RestoreError.entryNotFound(entryID)
        }
        guard entry.status == .completed, let currentDestURL = entry.destinationURL else {
            throw RestoreError.entryNotRestorable(entry.status)
        }

        let isDirectory = entry.isDirectory == true
        let matchesEntryIdentity: (URL) -> Bool = { url in
            guard let inspected = try? FileFingerprint.inspect(url) else { return false }
            if isDirectory {
                return (inspected.stat.st_mode & S_IFMT) == S_IFDIR
                    && inspected.fingerprint.volumeID == entry.fingerprint.volumeID
                    && inspected.fingerprint.inode == entry.fingerprint.inode
            }
            return inspected.fingerprint == entry.fingerprint
        }

        let currentFP: FileFingerprint
        let currentIsDir: Bool
        do {
            let inspected = try FileFingerprint.inspect(currentDestURL)
            currentFP = inspected.fingerprint
            currentIsDir = (inspected.stat.st_mode & S_IFMT) == S_IFDIR
        } catch let posix as POSIXError where posix.code == .ENOENT {
            throw RestoreError.destinationMissing(currentDestURL.path)
        }

        if isDirectory {
            guard currentIsDir,
                  currentFP.volumeID == entry.fingerprint.volumeID,
                  currentFP.inode == entry.fingerprint.inode else {
                throw RestoreError.fileModifiedOrReplaced(currentDestURL.path)
            }
        } else {
            guard currentFP == entry.fingerprint else {
                throw RestoreError.fileModifiedOrReplaced(currentDestURL.path)
            }
        }

        let originalURL = entry.sourceURL
        let originalParent = originalURL.deletingLastPathComponent()
        let parentDir = originalParent.resolvingSymlinksInPath()
        let baseName = originalURL.lastPathComponent

        // Legacy entries never recorded the original folder: fail closed with
        // a plain explanation instead of guessing where the file came from.
        guard entry.hasRecordedOriginalFolder else {
            throw RestoreError.originalFolderNotRecorded
        }
        // The original folder must still be the same real directory (never a symlink swapped in), or restore stops.
        guard let parentIdentity = Self.folderIdentity(parentDir),
              entry.originalFolder?.matchesPersisted(parentIdentity) == true else {
            throw RestoreError.renameFailed(code: ENOENT, message: "Original folder is missing, replaced, or is not a plain folder")
        }
        let parentFD = open(parentDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parentFD >= 0 else {
            throw RestoreError.renameFailed(code: errno, message: String(cString: strerror(errno)))
        }
        defer { close(parentFD) }
        var parentStat = Darwin.stat()
        guard fstat(parentFD, &parentStat) == 0,
              UInt64(parentStat.st_dev) == parentIdentity.volumeID,
              UInt64(parentStat.st_ino) == parentIdentity.inode else {
            throw RestoreError.renameFailed(code: EBUSY, message: "Original folder changed before restore")
        }
        let currentFolder = currentDestURL.deletingLastPathComponent()
        let currentFD = open(currentFolder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard currentFD >= 0 else { throw RestoreError.destinationMissing(currentFolder.path) }
        defer { close(currentFD) }
        var currentStat = Darwin.stat()
        guard fstat(currentFD, &currentStat) == 0 else { throw RestoreError.destinationMissing(currentFolder.path) }
        let currentIdentity = FolderIdentity(volumeID: UInt64(currentStat.st_dev), inode: UInt64(currentStat.st_ino), volumeUUID: parentIdentity.volumeUUID)
        beforeRenameHook?(parentDir)

        var lastErrorCode: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = Self.restoreCandidateFileName(baseName: baseName, attempt: attempt, isDirectory: isDirectory)
            let candidateURL = parentDir.appendingPathComponent(candidateName)
            guard originalParent.resolvingSymlinksInPath().path == parentDir.path,
                  Self.folderIdentity(parentDir) == parentIdentity else {
                throw RestoreError.renameFailed(code: EBUSY, message: "Original folder changed before restore; file left at \(currentDestURL.path)")
            }
            guard matchesEntryIdentity(currentDestURL) else {
                throw RestoreError.fileModifiedOrReplaced(currentDestURL.path)
            }
            try await journal.beginRestore(id: entryID, from: currentDestURL, to: candidateURL, fingerprint: currentFP)
            guard Self.folderIdentity(currentFolder) == currentIdentity,
                  originalParent.resolvingSymlinksInPath().path == parentDir.path,
                  Self.folderIdentity(parentDir) == parentIdentity,
                  matchesEntryIdentity(currentDestURL) else {
                try await journal.clearPendingRestore()
                throw RestoreError.fileModifiedOrReplaced(currentDestURL.path)
            }
            let rc = renameatx_np(currentFD, currentDestURL.lastPathComponent, parentFD, candidateName, UInt32(RENAME_EXCL))
            if rc == 0 {
                let parentUnchanged = originalParent.resolvingSymlinksInPath().path == parentDir.path && Self.folderIdentity(parentDir) == parentIdentity
                guard parentUnchanged, matchesEntryIdentity(candidateURL) else {
                    let returned = renameatx_np(parentFD, candidateName, currentFD, currentDestURL.lastPathComponent, UInt32(RENAME_EXCL)) == 0
                    if returned { try? await journal.clearPendingRestore() }
                    if !parentUnchanged { throw RestoreError.renameFailed(code: EBUSY, message: "Original folder changed during restore; file preserved at \(returned ? currentDestURL.path : "the original folder (which was moved)")") }
                    throw RestoreError.fileModifiedOrReplaced(returned ? currentDestURL.path : candidateURL.path)
                }
                try await journal.recordRestored(id: entryID, restoredURL: candidateURL)
                try await journal.clearPendingRestore()
                if let safetyGate {
                    await safetyGate.markRestoredExcluded(url: candidateURL, fingerprint: currentFP)
                }
                if let recentStore {
                    await recentStore.remove(originalURL: currentDestURL)
                }
                return RestoreResult(
                    entryID: entryID,
                    fromURL: currentDestURL,
                    restoredURL: candidateURL,
                    fingerprint: currentFP,
                    collided: attempt > 1
                )
            }
            let savedErrno = errno
            try await journal.clearPendingRestore()
            errno = savedErrno
            lastErrorCode = errno
            if lastErrorCode == EEXIST {
                continue
            }
            throw RestoreError.renameFailed(code: lastErrorCode, message: String(cString: strerror(lastErrorCode)))
        }
        throw RestoreError.tooManyCollisions
    }

    // MARK: - Collision Name Formatting

    public static func candidateFileName(baseName: String, attempt: Int) -> String {
        guard attempt > 1 else { return baseName }
        return suffixedName(baseName: baseName, suffix: " (\(attempt))")
    }

    /// A replacement filename must be one safe path component and keep the
    /// source file's extension (Smart Rename never changes the file type).
    static func isValidDesiredFileName(_ name: String, sourceExtension: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains(":"), !name.utf8.contains(0),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              (name as NSString).pathExtension.lowercased() == sourceExtension.lowercased() else { return false }
        return true
    }

    public static func restoreCandidateFileName(baseName: String, attempt: Int, isDirectory: Bool = false) -> String {
        guard attempt > 1 else { return baseName }
        let suffix = attempt == 2 ? " (restored)" : " (restored \(attempt - 1))"
        if isDirectory {
            return "\(baseName)\(suffix)"
        }
        return suffixedName(baseName: baseName, suffix: suffix)
    }

    private static func suffixedName(baseName: String, suffix: String) -> String {
        let ns = baseName as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        if ext.isEmpty {
            return "\(baseName)\(suffix)"
        }
        return "\(stem)\(suffix).\(ext)"
    }

    private static func canonicalFolderPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
