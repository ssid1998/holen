import Foundation

/// Deterministic in-memory/scripted `TorrentEngine` for isolated unit tests and UI previews.
public actor MockTorrentEngine: TorrentEngine {
    public let stagingRoot: URL
    public nonisolated let tasksStream: AsyncStream<[TorrentTask]>

    private let continuation: AsyncStream<[TorrentTask]>.Continuation
    private var tasksByID: [UUID: TorrentTask] = [:]

    public init(stagingRoot: URL) {
        self.stagingRoot = stagingRoot
        let (stream, continuation) = AsyncStream<[TorrentTask]>.makeStream()
        self.tasksStream = stream
        self.continuation = continuation
    }

    deinit {
        continuation.finish()
    }

    public func addMagnet(_ magnetURI: String, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask {
        let validated: ValidatedMagnetLink
        do {
            validated = try TorrentValidator.validateMagnet(magnetURI)
        } catch let error as TorrentValidationError {
            throw TorrentEngineError.validationFailed(error)
        }

        if tasksByID.values.contains(where: { $0.infoHash == validated.infoHash.hexString }) {
            throw TorrentEngineError.duplicateInfoHash(validated.infoHash.hexString)
        }

        let id = UUID()
        let taskStaging = TorrentStagingPaths.taskStagingDirectory(under: stagingRoot, taskID: id)
        try FileManager.default.createDirectory(at: taskStaging, withIntermediateDirectories: true)

        let displayName = validated.displayName?.removingPercentEncoding
            ?? validated.displayName
            ?? "Torrent \(validated.infoHash.hexString.prefix(8))"
        let task = TorrentTask(
            id: id,
            infoHash: validated.infoHash.hexString,
            name: displayName,
            source: .magnet(validated.rawURI),
            state: startPaused ? .paused : .fetchingMetadata,
            pieceProgress: .empty,
            totalBytes: validated.exactLength,
            stagingDirectory: taskStaging,
            destinationDirectory: destinationDirectory
        )
        tasksByID[id] = task
        emit()
        return task
    }

    public func addTorrentFile(_ fileURL: URL, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask {
        let meta: ValidatedTorrentMetadata
        do {
            meta = try TorrentValidator.validateTorrentFile(at: fileURL)
        } catch let error as TorrentValidationError {
            throw TorrentEngineError.validationFailed(error)
        }

        let id = UUID()
        let taskStaging = TorrentStagingPaths.taskStagingDirectory(under: stagingRoot, taskID: id)
        try FileManager.default.createDirectory(at: taskStaging, withIntermediateDirectories: true)

        let task = TorrentTask(
            id: id,
            infoHash: nil,
            name: meta.name,
            source: .torrentFile(fileURL),
            state: startPaused ? .paused : .downloading,
            pieceProgress: TorrentPieceProgress(totalPieces: meta.pieceCount, verifiedPieces: 0, pieceLength: meta.pieceLength),
            totalBytes: meta.totalLength,
            stagingDirectory: taskStaging,
            destinationDirectory: destinationDirectory
        )
        tasksByID[id] = task
        emit()
        return task
    }

    public func pause(id: UUID) async throws {
        guard var task = tasksByID[id] else { throw TorrentEngineError.taskNotFound(id) }
        guard task.state.canPause else {
            throw TorrentEngineError.invalidStateTransition(from: task.state, action: "pause")
        }
        task.state = .paused
        task.downloadBytesPerSecond = 0
        task.uploadBytesPerSecond = 0
        tasksByID[id] = task
        emit()
    }

    public func resume(id: UUID) async throws {
        guard var task = tasksByID[id] else { throw TorrentEngineError.taskNotFound(id) }
        guard task.state.canResume else {
            throw TorrentEngineError.invalidStateTransition(from: task.state, action: "resume")
        }
        task.state = task.pieceProgress.isComplete ? .seeding : .downloading
        task.errorMessage = nil
        tasksByID[id] = task
        emit()
    }

    public func remove(id: UUID, deleteData: Bool) async throws {
        guard let removed = tasksByID.removeValue(forKey: id) else {
            throw TorrentEngineError.taskNotFound(id)
        }
        if deleteData {
            try? FileManager.default.removeItem(at: removed.stagingDirectory)
        }
        emit()
    }

    // MARK: - Scripted Test Helpers

    public func currentTasks() -> [TorrentTask] {
        tasksByID.values.sorted { $0.addedAt < $1.addedAt }
    }

    public func updateTask(
        id: UUID,
        state: TorrentState,
        pieceProgress: TorrentPieceProgress,
        downloadedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        downloadSpeed: Int64 = 0,
        uploadSpeed: Int64 = 0,
        peers: Int = 0,
        seeds: Int = 0,
        errorMessage: String? = nil
    ) throws {
        guard var task = tasksByID[id] else { throw TorrentEngineError.taskNotFound(id) }
        task.state = state
        task.pieceProgress = pieceProgress
        if let totalBytes { task.totalBytes = totalBytes }
        if let downloadedBytes { task.downloadedBytes = downloadedBytes }
        task.downloadBytesPerSecond = downloadSpeed
        task.uploadBytesPerSecond = uploadSpeed
        task.connectedPeers = peers
        task.connectedSeeds = seeds
        task.errorMessage = errorMessage
        if state.hasCompletedPayload && pieceProgress.isComplete && task.completedAt == nil {
            task.completedAt = Date()
        }
        tasksByID[id] = task
        emit()
    }

    /// Writes a staged payload file into the task's staging directory and transitions it to 100% verified `.completed`.
    @discardableResult
    public func simulateCompletion(
        id: UUID,
        payloadFileName: String? = nil,
        payloadData: Data = Data("verified-torrent-payload".utf8),
        finalState: TorrentState = .completed
    ) throws -> URL {
        guard var task = tasksByID[id] else { throw TorrentEngineError.taskNotFound(id) }
        try FileManager.default.createDirectory(at: task.stagingDirectory, withIntermediateDirectories: true)
        let fileName = payloadFileName ?? task.name
        let stagedFile = task.stagingDirectory.appendingPathComponent(fileName)
        try payloadData.write(to: stagedFile, options: .atomic)

        let pieces = max(1, task.pieceProgress.totalPieces)
        task.pieceProgress = TorrentPieceProgress(
            totalPieces: pieces,
            verifiedPieces: pieces,
            pieceLength: task.pieceProgress.pieceLength,
            verifiedBitfield: Array(repeating: true, count: pieces)
        )
        task.totalBytes = Int64(payloadData.count)
        task.downloadedBytes = Int64(payloadData.count)
        task.downloadBytesPerSecond = 0
        task.state = finalState
        task.completedAt = Date()
        tasksByID[id] = task
        emit()
        return stagedFile
    }

    private func emit() {
        continuation.yield(currentTasks())
    }
}
