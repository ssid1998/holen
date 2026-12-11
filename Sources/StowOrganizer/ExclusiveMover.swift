import Darwin
import Foundation

public enum MoverError: LocalizedError, Equatable {
    case sourceNotRegularFile
    case destinationNotDirectory(URL)
    case crossVolumeUnsupported
    case tooManyCollisions(URL)
    case renameFailed(code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .sourceNotRegularFile: "Source is not a regular file"
        case .destinationNotDirectory(let url): "Destination exists and is not a folder: \(url.lastPathComponent)"
        case .crossVolumeUnsupported: "Cannot move across volumes in v1"
        case .tooManyCollisions(let url): "Too many filename collisions for \(url.lastPathComponent)"
        case .renameFailed(let code, let message): "Move failed (\(code)): \(message)"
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

    public var errorDescription: String? {
        switch self {
        case .entryNotFound: "Undo entry not found"
        case .entryNotRestorable(let status): "Entry cannot be restored (status: \(status.rawValue))"
        case .destinationMissing(let path): "File is no longer at \(path)"
        case .fileModifiedOrReplaced(let path): "File at \(path) was modified or replaced since Stow moved it"
        case .tooManyCollisions: "Too many filename collisions while restoring"
        case .renameFailed(let code, let message): "Restore failed (\(code)): \(message)"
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

    private var approvedExistingFolders: Set<String> = []
    private let maxCollisionAttempts = 1000

    public init(
        journal: UndoJournal,
        safetyGate: SafetyGate? = nil,
        recentStore: RecentDownloadsHardlinkStore? = nil,
        approvedExistingFolders: Set<URL> = []
    ) {
        self.journal = journal
        self.safetyGate = safetyGate
        self.recentStore = recentStore
        self.approvedExistingFolders = Set(approvedExistingFolders.map { Self.canonicalFolderPath($0) })
    }

    public func approveExistingFolder(_ folderURL: URL) {
        approvedExistingFolders.insert(Self.canonicalFolderPath(folderURL))
    }

    public func isExistingFolderApproved(_ folderURL: URL) -> Bool {
        approvedExistingFolders.contains(Self.canonicalFolderPath(folderURL))
    }

    /// Moves `sourceURL` into `destinationDirectory` exclusively without ever overwriting existing files.
    /// Existing subfolders created outside Stow require approval before Stow adds files to them.
    public func move(
        sourceURL: URL,
        toDirectory destinationDirectory: URL,
        batchID: UUID = UUID(),
        reason: String,
        sourceApp: String? = nil,
        tag: String? = nil
    ) async throws -> MoveOutcome {
        let (sourceFP, sourceStat) = try FileFingerprint.inspect(sourceURL)
        guard (sourceStat.st_mode & S_IFMT) == S_IFREG else {
            throw MoverError.sourceNotRegularFile
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destinationDirectory.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw MoverError.destinationNotDirectory(destinationDirectory)
            }
            let isManaged = ExtendedAttributes.isManagedFolder(destinationDirectory)
            let isApproved = approvedExistingFolders.contains(Self.canonicalFolderPath(destinationDirectory))
            if !isManaged && !isApproved {
                return .requiresFolderApproval(folder: destinationDirectory)
            }
        } else {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            try ExtendedAttributes.markManagedFolder(destinationDirectory)
        }

        let (destDirFP, _) = try FileFingerprint.inspect(destinationDirectory)
        guard sourceFP.volumeID == destDirFP.volumeID else {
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
            sourceApp: sourceApp,
            tag: tag
        )

        var lastErrorCode: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = Self.candidateFileName(baseName: desiredName, attempt: attempt)
            let candidateURL = destinationDirectory.appendingPathComponent(candidateName)
            let rc = renameatx_np(AT_FDCWD, sourceURL.path, AT_FDCWD, candidateURL.path, UInt32(RENAME_EXCL))
            if rc == 0 {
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

    /// Restores a previously moved file back to its original location if its fingerprint still matches.
    public func restore(entryID: UUID) async throws -> RestoreResult {
        guard let entry = try await journal.entry(id: entryID) else {
            throw RestoreError.entryNotFound(entryID)
        }
        guard entry.status == .completed, let currentDestURL = entry.destinationURL else {
            throw RestoreError.entryNotRestorable(entry.status)
        }

        let currentFP: FileFingerprint
        do {
            let inspected = try FileFingerprint.inspect(currentDestURL)
            currentFP = inspected.fingerprint
        } catch let posix as POSIXError where posix.code == .ENOENT {
            throw RestoreError.destinationMissing(currentDestURL.path)
        }

        guard currentFP == entry.fingerprint else {
            throw RestoreError.fileModifiedOrReplaced(currentDestURL.path)
        }

        let originalURL = entry.sourceURL
        let parentDir = originalURL.deletingLastPathComponent()
        let baseName = originalURL.lastPathComponent

        var lastErrorCode: Int32 = 0
        for attempt in 1...maxCollisionAttempts {
            let candidateName = Self.restoreCandidateFileName(baseName: baseName, attempt: attempt)
            let candidateURL = parentDir.appendingPathComponent(candidateName)
            let rc = renameatx_np(AT_FDCWD, currentDestURL.path, AT_FDCWD, candidateURL.path, UInt32(RENAME_EXCL))
            if rc == 0 {
                try await journal.recordRestored(id: entryID, restoredURL: candidateURL)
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

    public static func restoreCandidateFileName(baseName: String, attempt: Int) -> String {
        guard attempt > 1 else { return baseName }
        if attempt == 2 {
            return suffixedName(baseName: baseName, suffix: " (restored)")
        }
        return suffixedName(baseName: baseName, suffix: " (restored \(attempt - 1))")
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
