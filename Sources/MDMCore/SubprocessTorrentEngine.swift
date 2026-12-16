import Foundation

/// Request envelope sent as a single JSON line over stdin to `holen-torrentd`.
public struct TorrentHelperRequest: Codable, Equatable, Sendable {
    public let requestID: String
    public let command: String
    public let magnetURI: String?
    public let torrentFilePath: String?
    public let taskID: String?
    public let stagingDirectory: String?
    public let destinationDirectory: String?
    public let deleteData: Bool?
    public let startPaused: Bool?

    public init(
        requestID: String = UUID().uuidString,
        command: String,
        magnetURI: String? = nil,
        torrentFilePath: String? = nil,
        taskID: String? = nil,
        stagingDirectory: String? = nil,
        destinationDirectory: String? = nil,
        deleteData: Bool? = nil,
        startPaused: Bool? = nil
    ) {
        self.requestID = requestID
        self.command = command
        self.magnetURI = magnetURI
        self.torrentFilePath = torrentFilePath
        self.taskID = taskID
        self.stagingDirectory = stagingDirectory
        self.destinationDirectory = destinationDirectory
        self.deleteData = deleteData
        self.startPaused = startPaused
    }
}

/// Response or push event envelope emitted as a single JSON line on stdout by `holen-torrentd`.
public struct TorrentHelperMessage: Codable, Equatable, Sendable {
    public let type: String
    public let requestID: String?
    public let ok: Bool?
    public let error: String?
    public let task: TorrentTask?
    public let tasks: [TorrentTask]?

    public init(
        type: String,
        requestID: String? = nil,
        ok: Bool? = nil,
        error: String? = nil,
        task: TorrentTask? = nil,
        tasks: [TorrentTask]? = nil
    ) {
        self.type = type
        self.requestID = requestID
        self.ok = ok
        self.error = error
        self.task = task
        self.tasks = tasks
    }
}

/// Process-isolated `TorrentEngine` that communicates over JSON-lines stdin/stdout
/// with `Contents/Helpers/holen-torrentd` (or a configurable helper executable).
public actor SubprocessTorrentEngine: TorrentEngine {
    public static let helperBinaryName = "holen-torrentd"

    public let helperExecutableURL: URL
    public let helperArguments: [String]
    public let stagingRoot: URL
    public nonisolated let tasksStream: AsyncStream<[TorrentTask]>

    private let streamContinuation: AsyncStream<[TorrentTask]>.Continuation
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReadTask: Task<Void, Never>?
    private var pendingRequests: [String: CheckedContinuation<TorrentHelperMessage, Error>] = [:]
    private var tasksByID: [UUID: TorrentTask] = [:]
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public static func defaultBundledHelperURL(bundle: Bundle = .main) -> URL {
        bundle.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent(helperBinaryName, isDirectory: false)
    }

    public init(
        helperExecutableURL: URL = SubprocessTorrentEngine.defaultBundledHelperURL(),
        helperArguments: [String] = [],
        stagingRoot: URL
    ) {
        self.helperExecutableURL = helperExecutableURL
        self.helperArguments = helperArguments
        self.stagingRoot = stagingRoot

        let (stream, continuation) = AsyncStream<[TorrentTask]>.makeStream()
        self.tasksStream = stream
        self.streamContinuation = continuation

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    deinit {
        stdoutReadTask?.cancel()
        if let process, process.isRunning {
            process.terminate()
        }
        streamContinuation.finish()
    }

    public var isHelperAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: helperExecutableURL.path)
    }

    public var diagnosticsSummary: String {
        """
        Holen Torrents Helper Diagnostics
        Helper binary: \(Self.helperBinaryName)
        Expected path: \(helperExecutableURL.path)
        Installed & executable: \(isHelperAvailable ? "yes" : "no")
        Staging root: \(stagingRoot.path)
        """
    }

    public func addMagnet(_ magnetURI: String, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask {
        let validated: ValidatedMagnetLink
        do {
            validated = try TorrentValidator.validateMagnet(magnetURI)
        } catch let error as TorrentValidationError {
            throw TorrentEngineError.validationFailed(error)
        }

        let taskID = UUID()
        let taskStaging = TorrentStagingPaths.taskStagingDirectory(under: stagingRoot, taskID: taskID)
        try FileManager.default.createDirectory(at: taskStaging, withIntermediateDirectories: true)

        let request = TorrentHelperRequest(
            command: "add_magnet",
            magnetURI: validated.rawURI,
            taskID: taskID.uuidString,
            stagingDirectory: taskStaging.path,
            destinationDirectory: destinationDirectory.path,
            startPaused: startPaused
        )
        let response = try await sendRequest(request)
        guard let task = response.task else {
            throw TorrentEngineError.engineUnavailable("Torrent helper returned no task for add_magnet")
        }
        upsert(task: task)
        return task
    }

    public func addTorrentFile(_ fileURL: URL, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask {
        do {
            _ = try TorrentValidator.validateTorrentFile(at: fileURL)
        } catch let error as TorrentValidationError {
            throw TorrentEngineError.validationFailed(error)
        }

        let taskID = UUID()
        let taskStaging = TorrentStagingPaths.taskStagingDirectory(under: stagingRoot, taskID: taskID)
        try FileManager.default.createDirectory(at: taskStaging, withIntermediateDirectories: true)

        let request = TorrentHelperRequest(
            command: "add_torrent_file",
            torrentFilePath: fileURL.path,
            taskID: taskID.uuidString,
            stagingDirectory: taskStaging.path,
            destinationDirectory: destinationDirectory.path,
            startPaused: startPaused
        )
        let response = try await sendRequest(request)
        guard let task = response.task else {
            throw TorrentEngineError.engineUnavailable("Torrent helper returned no task for add_torrent_file")
        }
        upsert(task: task)
        return task
    }

    public func pause(id: UUID) async throws {
        let response = try await sendRequest(TorrentHelperRequest(command: "pause", taskID: id.uuidString))
        if let task = response.task {
            upsert(task: task)
        }
    }

    public func resume(id: UUID) async throws {
        let response = try await sendRequest(TorrentHelperRequest(command: "resume", taskID: id.uuidString))
        if let task = response.task {
            upsert(task: task)
        }
    }

    public func remove(id: UUID, deleteData: Bool) async throws {
        _ = try await sendRequest(TorrentHelperRequest(
            command: "remove",
            taskID: id.uuidString,
            deleteData: deleteData
        ))
        tasksByID.removeValue(forKey: id)
        emitTasks()
    }

    public func stop() {
        stdoutReadTask?.cancel()
        stdoutReadTask = nil
        if let stdinHandle {
            try? stdinHandle.close()
        }
        stdinHandle = nil
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        failAllPending(with: TorrentEngineError.engineUnavailable("Torrent helper stopped"))
    }

    // MARK: - Subprocess IPC

    private func ensureHelperRunning() throws {
        if let process, process.isRunning, stdinHandle != nil {
            return
        }

        guard FileManager.default.isExecutableFile(atPath: helperExecutableURL.path) else {
            throw TorrentEngineError.engineUnavailable(
                "Torrent helper binary is not bundled yet (\(helperExecutableURL.lastPathComponent) not found at \(helperExecutableURL.path))."
            )
        }

        let proc = Process()
        proc.executableURL = helperExecutableURL
        proc.arguments = helperArguments

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        proc.terminationHandler = { [weak self] terminated in
            let code = terminated.terminationStatus
            Task {
                await self?.handleHelperExit(status: code)
            }
        }

        do {
            try proc.run()
        } catch {
            throw TorrentEngineError.engineUnavailable("Failed to launch torrent helper: \(error.localizedDescription)")
        }

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting

        let readHandle = stdoutPipe.fileHandleForReading
        self.stdoutReadTask = Task.detached(priority: .utility) { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = readHandle.availableData
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<newlineIndex])
                    buffer.removeSubrange(...newlineIndex)
                    if !lineData.isEmpty {
                        await self?.handleStdoutLine(lineData)
                    }
                }
            }
        }
    }

    private func sendRequest(_ request: TorrentHelperRequest) async throws -> TorrentHelperMessage {
        try ensureHelperRunning()
        guard let stdinHandle else {
            throw TorrentEngineError.engineUnavailable("Torrent helper stdin is closed")
        }

        var line = try encoder.encode(request)
        line.append(0x0A)

        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[request.requestID] = continuation
            do {
                try stdinHandle.write(contentsOf: line)
            } catch {
                pendingRequests.removeValue(forKey: request.requestID)
                continuation.resume(throwing: TorrentEngineError.engineUnavailable("Failed to write to torrent helper: \(error.localizedDescription)"))
            }
        }
    }

    private func handleStdoutLine(_ lineData: Data) {
        guard let message = try? decoder.decode(TorrentHelperMessage.self, from: lineData) else {
            return
        }

        if let allTasks = message.tasks {
            tasksByID = Dictionary(uniqueKeysWithValues: allTasks.map { ($0.id, $0) })
            emitTasks()
        } else if let task = message.task {
            upsert(task: task)
        }

        if let requestID = message.requestID,
           let continuation = pendingRequests.removeValue(forKey: requestID) {
            if message.ok == false {
                let reason = message.error ?? "Torrent helper rejected command"
                continuation.resume(throwing: TorrentEngineError.engineUnavailable(reason))
            } else {
                continuation.resume(returning: message)
            }
        }
    }

    private func handleHelperExit(status: Int32) {
        stdoutReadTask?.cancel()
        stdoutReadTask = nil
        if let stdinHandle {
            try? stdinHandle.close()
        }
        stdinHandle = nil
        process = nil
        failAllPending(with: TorrentEngineError.engineUnavailable("Torrent helper exited with status \(status)"))
    }

    private func failAllPending(with error: Error) {
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: error)
        }
    }

    private func upsert(task: TorrentTask) {
        tasksByID[task.id] = task
        emitTasks()
    }

    private func emitTasks() {
        let sorted = tasksByID.values.sorted { $0.addedAt < $1.addedAt }
        streamContinuation.yield(sorted)
    }
}
