import Foundation
import Observation

/// Owns the download list, the queue, and every running transfer.
/// Status moves queued → (resolving) → downloading → (merging) → completed, with paused/failed as exits.
@MainActor @Observable
public final class DownloadManager {
    public struct Live: Equatable {
        public var speed: Double = 0
        public var connections: Int = 0
    }

    public private(set) var downloads: [Download] = []
    public private(set) var live: [UUID: Live] = [:]

    public var downloadDirectory: URL {
        didSet { defaults.set(downloadDirectory.path, forKey: "downloadDirectory") }
    }
    public var connectionsPerDownload: Int {
        didSet { defaults.set(connectionsPerDownload, forKey: "connectionsPerDownload") }
    }
    public var maxActiveDownloads: Int {
        didSet { defaults.set(maxActiveDownloads, forKey: "maxActiveDownloads"); pump() }
    }

    @ObservationIgnored public var onFinished: ((Download) -> Void)?
    @ObservationIgnored public var onInFlightStateChanged: (@Sendable (URL, Bool) async -> Void)?
    @ObservationIgnored public private(set) var activeInFlightPaths: Set<URL> = []
    @ObservationIgnored private var reservedOutputPaths: Set<String> = []
    @ObservationIgnored public let media: MediaResolver
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let stateFile: URL
    @ObservationIgnored private let partsDirectory: URL
    @ObservationIgnored private var transfers: [UUID: [Int: PartTransfer]] = [:]
    @ObservationIgnored private var streams: [UUID: StreamJob] = [:]
    @ObservationIgnored private var refreshedThisRun: Set<UUID> = []
    @ObservationIgnored private var lastSample: [UUID: (bytes: Int64, time: Date)] = [:]
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var ticks = 0

    public init(supportDirectory: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        stateFile = supportDirectory.appendingPathComponent("downloads.json")
        partsDirectory = supportDirectory.appendingPathComponent("Parts")
        media = MediaResolver(supportDirectory: supportDirectory)
        downloadDirectory = defaults.string(forKey: "downloadDirectory").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        connectionsPerDownload = (defaults.object(forKey: "connectionsPerDownload") as? Int) ?? 8
        maxActiveDownloads = (defaults.object(forKey: "maxActiveDownloads") as? Int) ?? 3
        try? FileManager.default.createDirectory(at: partsDirectory, withIntermediateDirectories: true)
        load()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        pump()
    }

    // MARK: Commands

    /// `start: false` is IDM's "Download Later": the download waits in Unfinished until resumed.
    @discardableResult
    public func add(url: URL, referrer: String? = nil, fileName: String? = nil, headers: [String: String] = [:],
                    directory: URL? = nil, note: String? = nil, sourceApp: String? = nil, tag: String? = nil,
                    start: Bool = true) -> Download {
        let name = fileName.flatMap { $0.isEmpty ? nil : MediaCatalog.sanitize($0) } ?? Self.fileName(from: url)
        var download = Download(source: .direct(url, referrer: referrer), fileName: name, directory: directory ?? downloadDirectory,
                                parts: [Part(url: url, headers: headers.merging(referrer.map { ["Referer": $0] } ?? [:]) { a, _ in a })],
                                sourceApp: sourceApp, tag: tag)
        download.requestedName = fileName == nil ? nil : name
        return insert(download, note: note, start: start)
    }

    @discardableResult
    public func addMedia(page: URL, optionID: String, fileName: String? = nil, directory: URL? = nil,
                         note: String? = nil, sourceApp: String? = nil, tag: String? = nil,
                         start: Bool = true) -> Download {
        var download = Download(source: .media(page: page, optionID: optionID), fileName: fileName.map(MediaCatalog.sanitize) ?? page.host ?? "video",
                                directory: directory ?? downloadDirectory, sourceApp: sourceApp, tag: tag)
        download.requestedName = fileName.map(MediaCatalog.sanitize)
        return insert(download, note: note, start: start)
    }

    /// Updates a completed download's stored directory and filename when the organizer moves or restores it (F5).
    @discardableResult
    public func syncMovedDownload(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let targetCanonical = sourceURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard let index = downloads.firstIndex(where: {
            $0.destination.standardizedFileURL.resolvingSymlinksInPath().path == targetCanonical
        }) else {
            return false
        }
        downloads[index].directory = destinationURL.deletingLastPathComponent()
        downloads[index].fileName = destinationURL.lastPathComponent
        save()
        return true
    }

    /// Updates a specific download's stored directory and filename by ID when moved or restored (F5).
    @discardableResult
    public func syncMovedDownload(id: UUID, to destinationURL: URL) -> Bool {
        guard let index = index(of: id) else { return false }
        downloads[index].directory = destinationURL.deletingLastPathComponent()
        downloads[index].fileName = destinationURL.lastPathComponent
        save()
        return true
    }

    private func insert(_ download: Download, note: String?, start: Bool) -> Download {
        var download = download
        download.note = note.flatMap { $0.isEmpty ? nil : $0 }
        download.status = start ? .queued : .paused
        downloads.insert(download, at: 0)
        save()
        pump()
        return download
    }

    public func setSpeedLimit(_ id: UUID, bytesPerSecond: Int64?) {
        guard let index = index(of: id) else { return }
        downloads[index].speedLimit = bytesPerSecond
        applySpeedLimit(id)
        // yt-dlp takes its limit at launch, so a running stream restarts; it keeps finished fragments.
        if streams[id] != nil {
            stopTransfers(id)
            downloads[index].status = .queued
            pump()
        }
        save()
    }

    /// Splits the download's limit evenly across its running parts.
    private func applySpeedLimit(_ id: UUID) {
        guard let index = index(of: id), let running = transfers[id], !running.isEmpty else { return }
        let share = downloads[index].speedLimit.map { max(1, $0 / Int64(running.count)) }
        running.values.forEach { $0.setSpeedLimit(share) }
    }

    public func pause(_ id: UUID) {
        guard let index = index(of: id) else { return }
        stopTransfers(id)
        if downloads[index].status.isActive || downloads[index].status == .queued, downloads[index].status != .merging {
            downloads[index].status = .paused
        }
        save()
        pump()
    }

    public func resume(_ id: UUID) {
        guard let index = index(of: id), downloads[index].status.canStart else { return }
        downloads[index].status = .queued
        save()
        pump()
    }

    public func remove(_ ids: Set<UUID>, deleteFiles: Bool) {
        for id in ids {
            stopTransfers(id)
            guard let download = downloads.first(where: { $0.id == id }) else { continue }
            removePartFiles(download)
            if deleteFiles, download.status == .completed {
                try? FileManager.default.trashItem(at: download.destination, resultingItemURL: nil)
            }
        }
        downloads.removeAll { ids.contains($0.id) }
        save()
        pump()
    }

    public func pauseAll() { downloads.filter { $0.status.isActive || $0.status == .queued }.forEach { pause($0.id) } }
    public func resumeAll() { downloads.filter(\.status.canStart).forEach { resume($0.id) } }

    // MARK: Lifecycle

    private func pump() {
        var active = downloads.filter(\.status.isActive).count
        for download in downloads.reversed() where download.status == .queued && active < maxActiveDownloads {
            active += 1
            begin(download.id)
        }
    }

    private func begin(_ id: UUID) {
        guard let index = index(of: id) else { return }
        refreshedThisRun.remove(id)
        if case .media = downloads[index].source, downloads[index].parts.isEmpty {
            resolveMedia(id, fresh: false)
        } else {
            downloads[index].status = .downloading
            startTransfers(id)
        }
    }

    private func resolveMedia(_ id: UUID, fresh: Bool) {
        guard let index = index(of: id), case .media(let page, let optionID) = downloads[index].source else { return }
        downloads[index].status = .resolving
        Task {
            do {
                let resolved = try await media.resolve(page: page, optionID: optionID, fresh: fresh)
                guard let index = self.index(of: id), downloads[index].status == .resolving else { return }
                if let format = resolved.streamFormat {
                    downloads[index].fileName = downloads[index].requestedName ?? resolved.fileName
                    return startStream(id, page: page, format: format)
                }
                if downloads[index].parts.count == resolved.parts.count {
                    for i in resolved.parts.indices {
                        downloads[index].parts[i].url = resolved.parts[i].url
                        downloads[index].parts[i].headers = resolved.parts[i].headers
                    }
                } else {
                    downloads[index].fileName = downloads[index].requestedName ?? resolved.fileName
                    downloads[index].parts = resolved.parts
                }
                downloads[index].status = .downloading
                startTransfers(id)
            } catch {
                guard let index = self.index(of: id), downloads[index].status == .resolving else { return }
                downloads[index].status = .failed(error.localizedDescription)
                save()
                pump()
            }
        }
    }

    private func startStream(_ id: UUID, page: URL, format: String) {
        guard let index = index(of: id) else { return }
        downloads[index].status = .downloading
        save()
        let base = partsDirectory.appendingPathComponent("\(id.uuidString)-stream")
        let speedLimit = downloads[index].speedLimit
        Task { [weak self] in
            guard let self else { return }
            do {
                let job = try await media.streamJob(page: page, format: format, outputBase: base,
                                                    speedLimit: speedLimit) { [weak self] progress in
                    Task { @MainActor in self?.streamProgress(id, progress) }
                }
                guard let index = self.index(of: id), downloads[index].status == .downloading else { return }
                streams[id] = job
                let file = try await job.run()
                streams[id] = nil
                finishStream(id, file: file)
            } catch {
                streams[id] = nil
                live[id] = nil
                guard let index = self.index(of: id), downloads[index].status == .downloading else { return }
                downloads[index].status = .failed(error.localizedDescription)
                save()
                pump()
            }
        }
    }

    private func streamProgress(_ id: UUID, _ progress: StreamJob.Progress) {
        guard let index = index(of: id), downloads[index].status == .downloading else { return }
        downloads[index].streamReceived = progress.received
        downloads[index].streamTotal = progress.total
        live[id] = Live(speed: progress.speed, connections: 1)
    }

    private func finishStream(_ id: UUID, file: URL) {
        guard let index = index(of: id) else { return }
        live[id] = nil
        let named = downloads[index].destination.deletingPathExtension().appendingPathExtension(file.pathExtension)
        let output = Self.uniqueURL(named, excluding: reservedOutputPaths)
        let canonical = output.standardizedFileURL.resolvingSymlinksInPath().path
        reservedOutputPaths.insert(canonical)
        activeInFlightPaths.insert(output)
        let source = downloads[index].source
        let sourceApp = downloads[index].sourceApp
        Task {
            await onInFlightStateChanged?(output, true)
            do {
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: file, to: output)
                DownloadMetadataWriter.apply(to: output, source: source, agentName: sourceApp)
                if let idx = self.index(of: id) {
                    downloads[idx].fileName = output.lastPathComponent
                    if let size = try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64 {
                        downloads[idx].streamReceived = size
                        downloads[idx].streamTotal = size
                    }
                    downloads[idx].status = .completed
                    downloads[idx].finishedAt = Date()
                    downloads[idx].stripSensitiveHeaders()
                    save()
                    removePartFiles(downloads[idx])
                    await onInFlightStateChanged?(output, false)
                    reservedOutputPaths.remove(canonical)
                    activeInFlightPaths.remove(output)
                    onFinished?(downloads[idx])
                } else {
                    await onInFlightStateChanged?(output, false)
                    reservedOutputPaths.remove(canonical)
                    activeInFlightPaths.remove(output)
                }
            } catch {
                await onInFlightStateChanged?(output, false)
                reservedOutputPaths.remove(canonical)
                activeInFlightPaths.remove(output)
                if let idx = self.index(of: id) {
                    downloads[idx].status = .failed(error.localizedDescription)
                }
            }
            save()
            pump()
        }
    }

    private func startTransfers(_ id: UUID) {
        guard let index = index(of: id) else { return }
        let download = downloads[index]
        var running: [Int: PartTransfer] = [:]
        for (i, part) in download.parts.enumerated() where !part.isComplete {
            let transfer = PartTransfer(part: part, fileURL: partFile(id, i), maxConnections: connectionsPerDownload) { [weak self] outcome in
                Task { @MainActor in self?.partFinished(id, i, outcome) }
            }
            if case .direct = download.source, part.segments.isEmpty {
                transfer.onFirstResponse = { [weak self] response in
                    guard let name = Self.serverFileName(response) else { return }
                    Task { @MainActor in
                        guard let self, let index = self.index(of: id) else { return }
                        self.downloads[index].fileName = name
                    }
                }
            }
            running[i] = transfer
            transfer.start()
        }
        transfers[id] = running
        applySpeedLimit(id)
        lastSample[id] = (download.receivedBytes, Date())
        save()
        if running.isEmpty { finalize(id) }
    }

    private func partFinished(_ id: UUID, _ partIndex: Int, _ outcome: PartTransfer.Outcome) {
        guard transfers[id]?.removeValue(forKey: partIndex) != nil, let index = index(of: id) else { return }
        switch outcome {
        case .completed(let part):
            downloads[index].parts[partIndex] = part
            if transfers[id]?.isEmpty ?? true { finalize(id) }
        case .failed(let error, let part):
            downloads[index].parts[partIndex] = part
            stopTransfers(id)
            if error == .http(403), case .media = downloads[index].source, !refreshedThisRun.contains(id) {
                refreshedThisRun.insert(id)
                resolveMedia(id, fresh: true)
            } else {
                downloads[index].status = .failed(error.message)
                save()
                pump()
            }
        }
    }

    private func finalize(_ id: UUID) {
        guard let index = index(of: id) else { return }
        transfers[id] = nil
        live[id] = nil
        let download = downloads[index]
        let output = Self.uniqueURL(download.destination, excluding: reservedOutputPaths)
        let canonical = output.standardizedFileURL.resolvingSymlinksInPath().path
        // Reserve the name and register in-flight before creating the 0-byte placeholder (F3).
        reservedOutputPaths.insert(canonical)
        activeInFlightPaths.insert(output)
        downloads[index].fileName = output.lastPathComponent
        downloads[index].status = download.parts.count > 1 ? .merging : .downloading
        let inputs = download.parts.indices.map { partFile(id, $0) }
        Task {
            await onInFlightStateChanged?(output, true)
            try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: output.path, contents: nil)
            do {
                if inputs.count == 2 {
                    let merged = partsDirectory.appendingPathComponent("\(id.uuidString)-merged.mp4")
                    try await Muxer.merge(video: inputs[0], audio: inputs[1], into: merged)
                    _ = try FileManager.default.replaceItemAt(output, withItemAt: merged)
                } else {
                    _ = try FileManager.default.replaceItemAt(output, withItemAt: inputs[0])
                }
                DownloadMetadataWriter.apply(to: output, source: download.source, agentName: download.sourceApp)
                await onInFlightStateChanged?(output, false)
                reservedOutputPaths.remove(canonical)
                activeInFlightPaths.remove(output)
                guard let index = self.index(of: id) else { return }
                removePartFiles(downloads[index])
                downloads[index].status = .completed
                downloads[index].finishedAt = Date()
                downloads[index].stripSensitiveHeaders()
                onFinished?(downloads[index])
            } catch {
                try? FileManager.default.removeItem(at: output)
                await onInFlightStateChanged?(output, false)
                reservedOutputPaths.remove(canonical)
                activeInFlightPaths.remove(output)
                guard let index = self.index(of: id) else { return }
                downloads[index].status = .failed(error.localizedDescription)
            }
            save()
            pump()
        }
    }

    private func stopTransfers(_ id: UUID) {
        streams.removeValue(forKey: id)?.cancel()
        guard let running = transfers.removeValue(forKey: id) else { return }
        live[id] = nil
        guard let index = index(of: id) else { return }
        for (i, transfer) in running {
            downloads[index].parts[i] = transfer.stop()
        }
    }

    private func tick() {
        let now = Date()
        for (id, running) in transfers {
            guard let index = index(of: id) else { continue }
            var connections = 0
            for (i, transfer) in running {
                let snapshot = transfer.snapshot()
                downloads[index].parts[i] = snapshot.part
                connections += snapshot.connections
            }
            let bytes = downloads[index].receivedBytes
            var state = live[id] ?? Live()
            if let last = lastSample[id], now.timeIntervalSince(last.time) > 0 {
                let instant = Double(bytes - last.bytes) / now.timeIntervalSince(last.time)
                state.speed = state.speed == 0 ? instant : state.speed * 0.7 + instant * 0.3
            }
            state.connections = connections
            live[id] = state
            lastSample[id] = (bytes, now)
        }
        ticks += 1
        if !transfers.isEmpty, ticks % 6 == 0 { save() }
    }

    // MARK: Storage

    private func index(of id: UUID) -> Int? { downloads.firstIndex { $0.id == id } }

    private func partFile(_ id: UUID, _ index: Int) -> URL {
        partsDirectory.appendingPathComponent("\(id.uuidString)-\(index).part")
    }

    private func removePartFiles(_ download: Download) {
        for i in download.parts.indices { try? FileManager.default.removeItem(at: partFile(download.id, i)) }
        let leftovers = (try? FileManager.default.contentsOfDirectory(at: partsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in leftovers where file.lastPathComponent.hasPrefix("\(download.id.uuidString)-stream") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateFile),
              let saved = try? JSONDecoder().decode([Download].self, from: data) else { return }
        var scrubbedAny = false
        downloads = saved.map { download in
            var download = download
            if download.status.isActive { download.status = .paused }
            // Legacy completed records may still carry Cookie/Authorization
            // from before stripping existed — scrub and re-save once.
            // Paused/failed records keep headers so resume/retry still works.
            if download.status == .completed {
                let before = download
                download.stripSensitiveHeaders()
                if download != before { scrubbedAny = true }
            }
            return download
        }
        if scrubbedAny { save() }
    }

    public func save() {
        guard let data = try? JSONEncoder().encode(downloads) else { return }
        try? data.write(to: stateFile, options: .atomic)
        // Active/paused downloads temporarily store credential headers here;
        // keep the file owner-only regardless of umask.
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: stateFile.path
        )
    }

    public static func fileName(from url: URL) -> String {
        let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return name.isEmpty || name == "/" ? (url.host ?? "download") : MediaCatalog.sanitize(name)
    }

    /// The server's name wins when it sends Content-Disposition: browsers hand over a placeholder name
    /// before they have seen that header.
    nonisolated static func serverFileName(_ response: HTTPURLResponse) -> String? {
        guard response.value(forHTTPHeaderField: "Content-Disposition") != nil, let name = response.suggestedFilename else { return nil }
        return MediaCatalog.sanitize(name)
    }

    static func uniqueURL(_ url: URL, excluding reserved: Set<String> = []) -> URL {
        let fm = FileManager.default
        let isTaken: (URL) -> Bool = { candidate in
            let canonical = candidate.standardizedFileURL.resolvingSymlinksInPath().path
            return fm.fileExists(atPath: candidate.path) || reserved.contains(canonical)
        }
        guard isTaken(url) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for n in 2... {
            let candidate = url.deletingLastPathComponent()
                .appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            if !isTaken(candidate) { return candidate }
        }
        return url
    }
}
