import Darwin
import Foundation
import MDMCore
import Observation

/// Coordinates BitTorrent transfers, registers staging directories with `SafetyGate`,
/// and hands off verified 100%-complete payloads from `TorrentsStaging` into the destination folder.
@MainActor
@Observable
public final class TorrentManager {
    public private(set) var tasks: [TorrentTask] = []
    public private(set) var handedOffTaskIDs: Set<UUID> = []
    public private(set) var handedOffPaths: [UUID: [URL]] = [:]
    public private(set) var isHelperAvailable: Bool = true
    public private(set) var helperDiagnostics: String = ""
    public var lastError: String?

    public let stagingRoot: URL
    public var defaultDestinationDirectory: URL

    @ObservationIgnored public var onHandoffCompleted: (@Sendable (UUID, [URL]) async -> Void)?

    @ObservationIgnored private let engine: any TorrentEngine
    @ObservationIgnored private let safetyGate: SafetyGate?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var registeredStagingPaths: Set<String> = []
    @ObservationIgnored private var handoffInProgress: Set<UUID> = []
    @ObservationIgnored private var handoffFailureMessages: [UUID: String] = [:]
    @ObservationIgnored private var preHandoffSnapshots: [UUID: TorrentTask] = [:]

    public init(
        engine: any TorrentEngine,
        stagingRoot: URL,
        defaultDestinationDirectory: URL,
        safetyGate: SafetyGate? = nil
    ) {
        self.engine = engine
        self.stagingRoot = stagingRoot
        self.defaultDestinationDirectory = defaultDestinationDirectory
        self.safetyGate = safetyGate
    }

    public var activeCount: Int {
        tasks.filter { $0.state.isActive || $0.state == .queued }.count
    }

    /// Registers `stagingRoot` with `SafetyGate` and begins observing `engine.tasksStream`.
    public func start() {
        guard streamTask == nil else { return }
        registerStagingIfNeeded(stagingRoot)

        Task { await refreshHelperAvailability() }

        let stream = engine.tasksStream
        streamTask = Task { [weak self] in
            for await updatedTasks in stream {
                guard !Task.isCancelled else { break }
                await self?.applyUpdatedTasks(updatedTasks)
            }
        }
    }

    public func refreshHelperAvailability() async {
        isHelperAvailable = await engine.isHelperAvailable
        helperDiagnostics = await engine.diagnosticsSummary
    }

    public func diagnosticsText() -> String {
        var lines: [String] = []
        if !helperDiagnostics.isEmpty { lines.append(helperDiagnostics) }
        if let lastError, !lastError.isEmpty { lines.append("Last error: \(lastError)") }
        lines.append("Tracked torrents: \(tasks.count)")
        return lines.joined(separator: "\n")
    }

    public func stop() {
        streamTask?.cancel()
        streamTask = nil
    }

    @discardableResult
    public func addMagnet(_ magnetURI: String, destinationDirectory: URL? = nil) async throws -> TorrentTask {
        lastError = nil
        registerStagingIfNeeded(stagingRoot)
        let destination = destinationDirectory ?? defaultDestinationDirectory
        do {
            let task = try await engine.addMagnet(magnetURI, destinationDirectory: destination)
            registerStagingIfNeeded(task.stagingDirectory)
            upsertLocal(task)
            return task
        } catch {
            if case TorrentEngineError.engineUnavailable = error {
                isHelperAvailable = false
            }
            lastError = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    public func addTorrentFile(_ fileURL: URL, destinationDirectory: URL? = nil) async throws -> TorrentTask {
        lastError = nil
        registerStagingIfNeeded(stagingRoot)
        let destination = destinationDirectory ?? defaultDestinationDirectory
        do {
            let task = try await engine.addTorrentFile(fileURL, destinationDirectory: destination)
            registerStagingIfNeeded(task.stagingDirectory)
            upsertLocal(task)
            return task
        } catch {
            if case TorrentEngineError.engineUnavailable = error {
                isHelperAvailable = false
            }
            lastError = error.localizedDescription
            throw error
        }
    }

    public func pause(id: UUID) async {
        lastError = nil
        do {
            try await engine.pause(id: id)
        } catch {
            if case TorrentEngineError.engineUnavailable = error { isHelperAvailable = false }
            lastError = error.localizedDescription
        }
    }

    public func resume(id: UUID) async {
        lastError = nil
        do {
            try await engine.resume(id: id)
        } catch {
            if case TorrentEngineError.engineUnavailable = error { isHelperAvailable = false }
            lastError = error.localizedDescription
        }
    }

    public func retry(id: UUID) async {
        lastError = nil
        if let original = preHandoffSnapshots[id], handoffFailureMessages[id] != nil {
            handoffFailureMessages.removeValue(forKey: id)
            upsertLocal(original)
            do {
                _ = try await handoffIfReady(original)
            } catch {
                recordHandoffFailure(for: original, error: error)
            }
            return
        }
        await resume(id: id)
    }

    public func pauseAll() async {
        for task in tasks where task.state.canPause {
            await pause(id: task.id)
        }
    }

    public func remove(id: UUID, deleteData: Bool = false) async {
        lastError = nil
        do {
            try await engine.remove(id: id, deleteData: deleteData)
            tasks.removeAll { $0.id == id }
            handoffFailureMessages.removeValue(forKey: id)
            preHandoffSnapshots.removeValue(forKey: id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func clearCompleted() async {
        let completedIDs = tasks.filter { $0.state == .completed }.map(\.id)
        for id in completedIDs {
            await remove(id: id, deleteData: false)
        }
    }

    /// Explicitly triggers verified handoff for a completed task (normally invoked automatically on stream updates).
    @discardableResult
    public func handoffIfReady(_ task: TorrentTask) async throws -> [URL] {
        guard task.isReadyForHandoff else { return [] }
        if let existing = handedOffPaths[task.id] {
            return existing
        }
        guard !handoffInProgress.contains(task.id) else { return [] }
        handoffInProgress.insert(task.id)
        defer { handoffInProgress.remove(task.id) }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: task.stagingDirectory.path) else {
            return []
        }

        let entries = try fileManager.contentsOfDirectory(
            at: task.stagingDirectory,
            includingPropertiesForKeys: nil,
            options: []
        )
        let eligible = entries.filter { url in
            let name = url.lastPathComponent
            return !name.hasPrefix(".") && !TorrentStagingGuard.isTorrentPartialName(name)
        }
        guard !eligible.isEmpty else { return [] }

        try fileManager.createDirectory(at: task.destinationDirectory, withIntermediateDirectories: true)

        var movedURLs: [URL] = []
        for source in eligible {
            let destination = try moveWithoutOverwriting(source: source, into: task.destinationDirectory, fileManager: fileManager)
            movedURLs.append(destination)
            if let safetyGate {
                await safetyGate.markDownloadEvidence(for: destination)
            }
        }

        handedOffTaskIDs.insert(task.id)
        handedOffPaths[task.id] = movedURLs
        if let callback = onHandoffCompleted {
            await callback(task.id, movedURLs)
        }
        return movedURLs
    }

    // MARK: - Private Helpers

    private func applyUpdatedTasks(_ updatedTasks: [TorrentTask]) async {
        var projected: [TorrentTask] = []
        projected.reserveCapacity(updatedTasks.count)
        for task in updatedTasks {
            registerStagingIfNeeded(task.stagingDirectory)
            if let message = handoffFailureMessages[task.id] {
                var failedTask = task
                failedTask.state = .failed
                failedTask.failureReason = .handoffFailed
                failedTask.errorMessage = message
                projected.append(failedTask)
            } else {
                projected.append(task)
            }
        }
        self.tasks = projected

        for task in updatedTasks where task.isReadyForHandoff && !handedOffTaskIDs.contains(task.id) && handoffFailureMessages[task.id] == nil {
            do {
                _ = try await handoffIfReady(task)
            } catch {
                recordHandoffFailure(for: task, error: error)
            }
        }
    }

    private func recordHandoffFailure(for task: TorrentTask, error: Error) {
        let message = error.localizedDescription
        preHandoffSnapshots[task.id] = task
        handoffFailureMessages[task.id] = message
        lastError = "Handoff failed for \(task.name): \(message)"
        var failedTask = task
        failedTask.state = .failed
        failedTask.failureReason = .handoffFailed
        failedTask.errorMessage = message
        upsertLocal(failedTask)
    }

    private func upsertLocal(_ task: TorrentTask) {
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        } else {
            tasks.append(task)
        }
    }

    private func registerStagingIfNeeded(_ url: URL) {
        let canonical = url.resolvingSymlinksInPath().path
        guard registeredStagingPaths.insert(canonical).inserted, let safetyGate else { return }
        Task {
            await safetyGate.registerTorrentStagingDirectory(url)
        }
    }

    /// Moves `source` into `destinationDirectory` without ever overwriting an existing entry.
    private func moveWithoutOverwriting(source: URL, into destinationDirectory: URL, fileManager: FileManager) throws -> URL {
        let originalName = source.lastPathComponent
        let ext = (originalName as NSString).pathExtension
        let stem = ext.isEmpty ? originalName : (originalName as NSString).deletingPathExtension

        for attempt in 1...1000 {
            let candidateName: String
            if attempt == 1 {
                candidateName = originalName
            } else if ext.isEmpty {
                candidateName = "\(stem) (\(attempt))"
            } else {
                candidateName = "\(stem) (\(attempt)).\(ext)"
            }

            let destination = destinationDirectory.appendingPathComponent(candidateName)
            let result = renameatx_np(AT_FDCWD, source.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL))
            if result == 0 {
                return destination
            }

            let code = errno
            if code == EEXIST {
                continue
            }
            if code == EXDEV {
                // Cross-volume fallback: only copy if destination doesn't exist, then remove staging copy.
                if fileManager.fileExists(atPath: destination.path) {
                    continue
                }
                try fileManager.copyItem(at: source, to: destination)
                try? fileManager.removeItem(at: source)
                return destination
            }

            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))]
            )
        }

        throw MoverError.tooManyCollisions(destinationDirectory.appendingPathComponent(originalName))
    }
}
