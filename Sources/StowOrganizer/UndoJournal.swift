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
    public let reason: String
    public let sourceApp: String?
    public let tag: String?
    public var status: Status
    public var errorMessage: String?

    public var sourceURL: URL { URL(fileURLWithPath: sourcePath) }
    public var destinationURL: URL? { actualDestinationPath.map { URL(fileURLWithPath: $0) } }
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
    let reason: String?
    let sourceApp: String?
    let tag: String?
    let errorMessage: String?
}

/// Append-only JSON Lines Undo journal with disk flush and startup inode reconciliation.
public actor UndoJournal {
    public let fileURL: URL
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
        timestamp: Date = Date()
    ) throws -> UUID {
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
            reason: reason,
            sourceApp: sourceApp,
            tag: tag,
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty, let content = String(data: data, encoding: .utf8) else { return [] }

        var byID: [UUID: UndoJournalEntry] = [:]
        var order: [UUID] = []

        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            guard let record = try? decoder.decode(JournalRecord.self, from: lineData) else { continue }

            switch record.kind {
            case .intent:
                guard let batchID = record.batchID,
                      let sourcePath = record.sourcePath,
                      let destDir = record.plannedDestinationDirectory,
                      let desired = record.desiredFileName,
                      let fp = record.fingerprint,
                      let reason = record.reason else { continue }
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
                    reason: reason,
                    sourceApp: record.sourceApp,
                    tag: record.tag,
                    status: .pending,
                    errorMessage: nil
                )
                if byID[record.id] == nil { order.append(record.id) }
                byID[record.id] = entry

            case .done:
                guard var existing = byID[record.id] else { continue }
                existing.actualDestinationPath = record.actualDestinationPath
                existing.status = .completed
                byID[record.id] = existing

            case .failed:
                guard var existing = byID[record.id] else { continue }
                existing.status = .failed
                existing.errorMessage = record.errorMessage
                byID[record.id] = existing

            case .restored:
                guard var existing = byID[record.id] else { continue }
                existing.status = .restored
                existing.restoredPath = record.restoredPath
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
        let all = try entries()
        var reconciled: [UndoJournalEntry] = []

        for var entry in all where entry.status == .pending {
            let sourceExists = fileManager.fileExists(atPath: entry.sourcePath)
            if sourceExists {
                try recordFailed(id: entry.id, error: "interrupted before move")
                continue
            }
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
            try recordFailed(id: entry.id, error: "interrupted; destination not found")
        }
        return reconciled
    }

    /// Prunes entries older than `maxRetentionDays` or beyond `maxRetainedEntries`.
    public func prune(now: Date = Date()) throws {
        let all = try entries()
        guard !all.isEmpty else { return }
        let cutoff = now.addingTimeInterval(-TimeInterval(maxRetentionDays) * 86_400)
        var kept = all.filter { $0.timestamp >= cutoff }
        if kept.count > maxRetainedEntries {
            kept = Array(kept.suffix(maxRetainedEntries))
        }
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
