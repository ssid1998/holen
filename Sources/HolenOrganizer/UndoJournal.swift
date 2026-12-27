import Foundation

public struct UndoJournalEntry: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case pending
        case completed
        case failed
        case restored
    }

    public let id: UUID
    public let batchID: UUID
    public let timestamp: Date
    public let sourcePath: String
    public let plannedDestinationDirectory: String
    public let desiredFileName: String
    public var actualDestinationPath: String?
    public var restoredPath: String?
    public let fingerprint: FileFingerprint
    var originalFolder: ExclusiveMover.FolderIdentity? = nil
    public let reason: String
    public let sourceApp: String?
    public let tag: String?
    public var status: Status
    public var errorMessage: String?
    /// Plain-language why line recorded at move time; nil for older entries.
    public let whyLine: String?
    /// True when this journal entry represents an atomic whole-folder move.
    public var isDirectory: Bool? = nil

    public var sourceURL: URL { URL(fileURLWithPath: sourcePath) }
    public var destinationURL: URL? { actualDestinationPath.map { URL(fileURLWithPath: $0) } }

    /// Older journal entries predate recording the original folder. Restore
    /// must fail closed for those instead of guessing a destination.
    public var hasRecordedOriginalFolder: Bool { originalFolder != nil }
}

private enum JournalRecordKind: String, Codable {
    case intent
    case done
    case failed
    case restored
}

private struct JournalRecord: Codable {
    let kind: JournalRecordKind
    let id: UUID
    let timestamp: Date
    let batchID: UUID?
    let sourcePath: String?
    let plannedDestinationDirectory: String?
    let desiredFileName: String?
    let actualDestinationPath: String?
    let restoredPath: String?
    let fingerprint: FileFingerprint?
    var originalFolder: ExclusiveMover.FolderIdentity? = nil
    let reason: String?
    let sourceApp: String?
    let tag: String?
    var whyLine: String? = nil
    var isDirectory: Bool? = nil
    let errorMessage: String?
}

private struct PendingRestore: Codable {
    let id: UUID
    let fromPath: String
    let toPath: String
    let fingerprint: FileFingerprint
}

public struct RecoveryIssue: Identifiable, Sendable {
    public let id: UUID
    public let sourcePath: String
    public let destinationPath: String
    public let isRestore: Bool
}

public enum UndoJournalError: LocalizedError {
    case corrupt
    case recoveryRequired
    public var errorDescription: String? {
        switch self {
        case .corrupt: "Undo history is damaged; sorting is paused to protect your files."
        case .recoveryRequired: "An interrupted move needs recovery before sorting can continue."
        }
    }
}

/// Append-only JSON Lines Undo journal with disk flush and startup inode reconciliation.
public actor UndoJournal {
    public nonisolated let fileURL: URL
    public let maxRetainedEntries: Int
    public let maxRetentionDays: Int

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        fileURL: URL,
        maxRetainedEntries: Int = 500,
        maxRetentionDays: Int = 30
    ) {
        self.fileURL = fileURL
        self.maxRetainedEntries = maxRetainedEntries
        self.maxRetentionDays = maxRetentionDays

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func recordIntent(
        id: UUID = UUID(),
        batchID: UUID,
        sourceURL: URL,
        destinationDirectory: URL,
        desiredFileName: String,
        fingerprint: FileFingerprint,
        reason: String,
        sourceApp: String? = nil,
        tag: String? = nil,
        whyLine: String? = nil,
        timestamp: Date = Date(),
        parentVolumeID: UInt64? = nil,
        parentInode: UInt64? = nil,
        isDirectory: Bool? = nil
    ) throws -> UUID {
        let history = try entries() // Refuse to move files if undo history is unreadable.
        guard !history.contains(where: { $0.status == .pending }), !hasPendingRestore() else { throw UndoJournalError.recoveryRequired }
        let record = JournalRecord(
            kind: .intent,
            id: id,
            timestamp: timestamp,
            batchID: batchID,
            sourcePath: sourceURL.path,
            plannedDestinationDirectory: destinationDirectory.path,
            desiredFileName: desiredFileName,
            actualDestinationPath: nil,
            restoredPath: nil,
            fingerprint: fingerprint,
            originalFolder: parentVolumeID.flatMap { volume in parentInode.map { ExclusiveMover.FolderIdentity(volumeID: volume, inode: $0) } } ?? ExclusiveMover.folderIdentity(sourceURL.deletingLastPathComponent().resolvingSymlinksInPath()),
            reason: reason,
            sourceApp: sourceApp,
            tag: tag,
            whyLine: whyLine,
            isDirectory: isDirectory,
            errorMessage: nil
        )
        try append(record)
        return id
    }

    public func recordDone(id: UUID, actualDestinationURL: URL, timestamp: Date = Date()) throws {
        let record = JournalRecord(
            kind: .done,
            id: id,
            timestamp: timestamp,
            batchID: nil,
            sourcePath: nil,
            plannedDestinationDirectory: nil,
            desiredFileName: nil,
            actualDestinationPath: actualDestinationURL.path,
            restoredPath: nil,
            fingerprint: nil,
            reason: nil,
            sourceApp: nil,
            tag: nil,
            errorMessage: nil
        )
        try append(record)
    }

    public func recordFailed(id: UUID, error: String, timestamp: Date = Date()) throws {
        let record = JournalRecord(
            kind: .failed,
            id: id,
            timestamp: timestamp,
            batchID: nil,
            sourcePath: nil,
            plannedDestinationDirectory: nil,
            desiredFileName: nil,
            actualDestinationPath: nil,
            restoredPath: nil,
            fingerprint: nil,
            reason: nil,
            sourceApp: nil,
            tag: nil,
            errorMessage: error
        )
        try append(record)
    }

    private var pendingRestoreURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("pending-restore.json") }

    public func hasPendingRestore() -> Bool { FileManager.default.fileExists(atPath: pendingRestoreURL.path) }

    public func beginRestore(id: UUID, from: URL, to: URL, fingerprint: FileFingerprint) throws {
        guard !hasPendingRestore() else { throw UndoJournalError.recoveryRequired }
        try FileManager.default.createDirectory(at: pendingRestoreURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let marker = PendingRestore(id: id, fromPath: from.path, toPath: to.path, fingerprint: fingerprint)
        try encoder.encode(marker).write(to: pendingRestoreURL, options: .atomic)
    }

    public func clearPendingRestore() throws {
        if hasPendingRestore() { try FileManager.default.removeItem(at: pendingRestoreURL) }
    }

    private func reconcileRestore() throws {
        guard hasPendingRestore() else { return }
        guard let data = try? Data(contentsOf: pendingRestoreURL),
              let marker = try? decoder.decode(PendingRestore.self, from: data),
              let entry = try entries().first(where: { $0.id == marker.id }) else { throw UndoJournalError.corrupt }
        let oldURL = URL(fileURLWithPath: marker.fromPath)
        let newURL = URL(fileURLWithPath: marker.toPath)
        if let fingerprint = try? FileFingerprint.inspect(newURL).fingerprint, fingerprint == marker.fingerprint {
            if entry.status != .restored { try recordRestored(id: marker.id, restoredURL: newURL) }
            try clearPendingRestore()
        } else if let fingerprint = try? FileFingerprint.inspect(oldURL).fingerprint, fingerprint == marker.fingerprint {
            try clearPendingRestore()
        } else {
            throw UndoJournalError.recoveryRequired
        }
    }

    public func recordRestored(id: UUID, restoredURL: URL, timestamp: Date = Date()) throws {
        let record = JournalRecord(
            kind: .restored,
            id: id,
            timestamp: timestamp,
            batchID: nil,
            sourcePath: nil,
            plannedDestinationDirectory: nil,
            desiredFileName: nil,
            actualDestinationPath: nil,
            restoredPath: restoredURL.path,
            fingerprint: nil,
            reason: nil,
            sourceApp: nil,
            tag: nil,
            errorMessage: nil
        )
        try append(record)
    }

    public func entries() throws -> [UndoJournalEntry] {
        try repairInterruptedAppend()
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        if data.isEmpty { return [] }
        guard let content = String(data: data, encoding: .utf8) else { throw UndoJournalError.corrupt }

        var byID: [UUID: UndoJournalEntry] = [:]
        var order: [UUID] = []

        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            guard let record = try? decoder.decode(JournalRecord.self, from: lineData) else { throw UndoJournalError.corrupt }

            switch record.kind {
            case .intent:
                guard let batchID = record.batchID,
                      let sourcePath = record.sourcePath,
                      let destDir = record.plannedDestinationDirectory,
                      let desired = record.desiredFileName,
                      let fp = record.fingerprint,
                      let reason = record.reason else { throw UndoJournalError.corrupt }
                let entry = UndoJournalEntry(
                    id: record.id,
                    batchID: batchID,
                    timestamp: record.timestamp,
                    sourcePath: sourcePath,
                    plannedDestinationDirectory: destDir,
                    desiredFileName: desired,
                    actualDestinationPath: nil,
                    restoredPath: nil,
                    fingerprint: fp,
                    originalFolder: record.originalFolder,
                    reason: reason,
                    sourceApp: record.sourceApp,
                    tag: record.tag,
                    status: .pending,
                    errorMessage: nil,
                    whyLine: record.whyLine,
                    isDirectory: record.isDirectory
                )
                if byID[record.id] == nil { order.append(record.id) }
                byID[record.id] = entry

            case .done:
                guard var existing = byID[record.id], let path = record.actualDestinationPath else { throw UndoJournalError.corrupt }
                existing.actualDestinationPath = path
                existing.status = .completed
                byID[record.id] = existing

            case .failed:
                guard var existing = byID[record.id] else { throw UndoJournalError.corrupt }
                existing.status = .failed
                existing.errorMessage = record.errorMessage
                byID[record.id] = existing

            case .restored:
                guard var existing = byID[record.id], let path = record.restoredPath else { throw UndoJournalError.corrupt }
                existing.status = .restored
                existing.restoredPath = path
                byID[record.id] = existing
            }
        }

        return order.compactMap { byID[$0] }
    }

    public func entry(id: UUID) throws -> UndoJournalEntry? {
        try entries().first { $0.id == id }
    }

    /// Reconciles `pending` intent records on launch by locating matching `(volumeID, inode)` in the destination folder.
    @discardableResult
    public func reconcileUnfinished(fileManager: FileManager = .default) throws -> [UndoJournalEntry] {
        try repairInterruptedAppend()
        try reconcileRestore()
        let all = try entries()
        var reconciled: [UndoJournalEntry] = []

        for var entry in all where entry.status == .pending {
            // Look for the moved inode first: a different file may have appeared at the old path.
            let destDir = URL(fileURLWithPath: entry.plannedDestinationDirectory)
            if let children = try? fileManager.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil) {
                var matchedURL: URL?
                for child in children {
                    if let (fp, _) = try? FileFingerprint.inspect(child),
                       fp.volumeID == entry.fingerprint.volumeID,
                       fp.inode == entry.fingerprint.inode {
                        matchedURL = child
                        break
                    }
                }
                if let matchedURL {
                    try recordDone(id: entry.id, actualDestinationURL: matchedURL)
                    entry.actualDestinationPath = matchedURL.path
                    entry.status = .completed
                    reconciled.append(entry)
                    continue
                }
            }
            // A different file at the old path does not prove that the original survived.
            // Leave the intent pending and stop sorting when its location is unknown.
            guard let source = try? FileFingerprint.inspect(entry.sourceURL).fingerprint,
                  source.volumeID == entry.fingerprint.volumeID,
                  source.inode == entry.fingerprint.inode else {
                throw UndoJournalError.recoveryRequired
            }
            try recordFailed(id: entry.id, error: "interrupted before move; original file remains at source")
        }
        return reconciled
    }

    /// Lists operations that require an explicit user decision. No files are moved.
    public func recoveryIssues() throws -> [RecoveryIssue] {
        var issues: [RecoveryIssue] = []
        for entry in try entries() where entry.status == .pending {
            let source = try? FileFingerprint.inspect(entry.sourceURL).fingerprint
            let sourceMatches = source?.volumeID == entry.fingerprint.volumeID && source?.inode == entry.fingerprint.inode
            let folder = URL(fileURLWithPath: entry.plannedDestinationDirectory)
            let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let destinationMatches = children.contains { child in
                guard let fp = try? FileFingerprint.inspect(child).fingerprint else { return false }
                return fp.volumeID == entry.fingerprint.volumeID && fp.inode == entry.fingerprint.inode
            }
            if !sourceMatches && !destinationMatches {
                issues.append(RecoveryIssue(id: entry.id, sourcePath: entry.sourcePath,
                    destinationPath: folder.appendingPathComponent(entry.desiredFileName).path, isRestore: false))
            }
        }
        if hasPendingRestore() {
            guard let marker = try? decoder.decode(PendingRestore.self, from: Data(contentsOf: pendingRestoreURL)),
                  try entry(id: marker.id) != nil else { throw UndoJournalError.corrupt }
            let from = try? FileFingerprint.inspect(URL(fileURLWithPath: marker.fromPath)).fingerprint
            let to = try? FileFingerprint.inspect(URL(fileURLWithPath: marker.toPath)).fingerprint
            if from != marker.fingerprint && to != marker.fingerprint {
                issues.append(RecoveryIssue(id: marker.id, sourcePath: marker.fromPath, destinationPath: marker.toPath, isRestore: true))
            }
        }
        return issues
    }

    /// Records the user's explicit decision without changing either file.
    public func resolveRecovery(_ issue: RecoveryIssue) throws {
        guard let current = try recoveryIssues().first(where: { $0.id == issue.id && $0.isRestore == issue.isRestore && $0.sourcePath == issue.sourcePath && $0.destinationPath == issue.destinationPath }) else {
            throw UndoJournalError.recoveryRequired
        }
        try recordFailed(id: current.id, error: "User resolved interrupted \(current.isRestore ? "restore" : "move"); no files moved by resolution. Paths: \(current.sourcePath) → \(current.destinationPath)")
        if current.isRestore { try clearPendingRestore() }
    }

    /// Prunes entries older than `maxRetentionDays` or beyond `maxRetainedEntries`.
    public func prune(now: Date = Date()) throws {
        let all = try entries()
        guard !all.isEmpty else { return }
        // An entry referenced by a pending-restore marker must survive pruning,
        // however old it is: startup reconciliation needs it to finish or
        // report the interrupted restore. An unreadable marker fails closed.
        var pendingRestoreEntryID: UUID?
        if hasPendingRestore() {
            guard let data = try? Data(contentsOf: pendingRestoreURL),
                  let marker = try? decoder.decode(PendingRestore.self, from: data) else {
                throw UndoJournalError.corrupt
            }
            pendingRestoreEntryID = marker.id
        }
        let cutoff = now.addingTimeInterval(-TimeInterval(maxRetentionDays) * 86_400)
        let pending = all.filter { $0.status == .pending }
        let settled = all.filter { $0.status != .pending && $0.timestamp >= cutoff }
        let settledLimit = max(0, maxRetainedEntries - pending.count)
        let keptSettled = settled.count > settledLimit ? Array(settled.suffix(settledLimit)) : settled
        var keptIDs = Set(pending.map(\.id)).union(keptSettled.map(\.id))
        if let pendingRestoreEntryID { keptIDs.insert(pendingRestoreEntryID) }
        let kept = all.filter { keptIDs.contains($0.id) }
        guard kept.count != all.count else { return }

        var lines: [Data] = []
        for entry in kept {
            let intent = JournalRecord(
                kind: .intent,
                id: entry.id,
                timestamp: entry.timestamp,
                batchID: entry.batchID,
                sourcePath: entry.sourcePath,
                plannedDestinationDirectory: entry.plannedDestinationDirectory,
                desiredFileName: entry.desiredFileName,
                actualDestinationPath: nil,
                restoredPath: nil,
                fingerprint: entry.fingerprint,
                originalFolder: entry.originalFolder,
                reason: entry.reason,
                sourceApp: entry.sourceApp,
                tag: entry.tag,
                errorMessage: nil
            )
            lines.append(try encoder.encode(intent))
            switch entry.status {
            case .pending:
                break
            case .completed:
                if let path = entry.actualDestinationPath {
                    lines.append(try encoder.encode(JournalRecord(
                        kind: .done, id: entry.id, timestamp: entry.timestamp,
                        batchID: nil, sourcePath: nil, plannedDestinationDirectory: nil,
                        desiredFileName: nil, actualDestinationPath: path, restoredPath: nil,
                        fingerprint: nil, reason: nil, sourceApp: nil, tag: nil, errorMessage: nil
                    )))
                }
            case .failed:
                lines.append(try encoder.encode(JournalRecord(
                    kind: .failed, id: entry.id, timestamp: entry.timestamp,
                    batchID: nil, sourcePath: nil, plannedDestinationDirectory: nil,
                    desiredFileName: nil, actualDestinationPath: nil, restoredPath: nil,
                    fingerprint: nil, reason: nil, sourceApp: nil, tag: nil, errorMessage: entry.errorMessage
                )))
            case .restored:
                if let path = entry.actualDestinationPath {
                    lines.append(try encoder.encode(JournalRecord(
                        kind: .done, id: entry.id, timestamp: entry.timestamp,
                        batchID: nil, sourcePath: nil, plannedDestinationDirectory: nil,
                        desiredFileName: nil, actualDestinationPath: path, restoredPath: nil,
                        fingerprint: nil, reason: nil, sourceApp: nil, tag: nil, errorMessage: nil
                    )))
                }
                lines.append(try encoder.encode(JournalRecord(
                    kind: .restored, id: entry.id, timestamp: entry.timestamp,
                    batchID: nil, sourcePath: nil, plannedDestinationDirectory: nil,
                    desiredFileName: nil, actualDestinationPath: nil, restoredPath: entry.restoredPath,
                    fingerprint: nil, reason: nil, sourceApp: nil, tag: nil, errorMessage: nil
                )))
            }
        }

        var output = Data()
        for line in lines {
            output.append(line)
            output.append(0x0A)
        }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try output.write(to: fileURL, options: .atomic)
    }

    // A rename only starts after its intent is flushed. Preserve a damaged
    // tail for inspection and reconcile every complete intent before resuming.
    private func repairInterruptedAppend() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        var bytes = try Data(contentsOf: fileURL)
        guard !bytes.isEmpty, bytes.last != 10 else { return }
        let start = bytes.lastIndex(of: 10).map { $0 + 1 } ?? 0
        if (try? decoder.decode(JournalRecord.self, from: bytes[start...])) != nil {
            bytes.append(10)
        } else {
            for line in bytes[..<start].split(separator: 10) {
                guard (try? decoder.decode(JournalRecord.self, from: Data(line))) != nil else {
                    throw UndoJournalError.corrupt
                }
            }
            try bytes.write(to: fileURL.appendingPathExtension("backup-" + UUID().uuidString), options: .withoutOverwriting)
            bytes.removeSubrange(start...)
        }
        try bytes.write(to: fileURL, options: .atomic)
    }

    private func append(_ record: JournalRecord) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        var data = try encoder.encode(record)
        data.append(0x0A)
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
}
