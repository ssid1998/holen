import Foundation
import XCTest
@testable import HolenCore
@testable import HolenOrganizer

final class TorrentStagingGuardTests: XCTestCase {
    private var root: URL!
    private var downloads: URL!
    private var support: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentStagingGuardTests-\(UUID().uuidString)", isDirectory: true)
        downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testHiddenStagingDirectoryIsExcludedFromScopeGateWatcherSweepAndMover() async throws {
        let stagingDir = TorrentStagingPaths.hiddenStagingRoot(in: downloads)
        let taskDir = TorrentStagingPaths.taskStagingDirectory(under: stagingDir, taskID: UUID())
        try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)

        let stagedFile = taskDir.appendingPathComponent("ubuntu.iso")
        try Data("active-torrent-bytes".utf8).write(to: stagedFile)

        // ScopeFilter explicitly classifies both the staging directory and its children as .torrentStaging.
        XCTAssertEqual(ScopeFilter.inspectCandidate(stagingDir, in: downloads), .failure(.torrentStaging))
        XCTAssertEqual(ScopeFilter.inspectCandidate(stagedFile, in: downloads), .failure(.torrentStaging))

        // DirectoryWatcher omits the hidden staging directory from top-level scans.
        let watcher = DirectoryWatcher(roots: [downloads], onBatch: { _ in })
        let scanned = watcher.scanTopLevelEntries()
        XCTAssertFalse(scanned.contains { $0.lastPathComponent == TorrentStagingGuard.hiddenStagingDirectoryName })

        // SafetyGate skips staged paths.
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let gateDecision = await gate.evaluateOnce(url: stagedFile, in: downloads)
        XCTAssertEqual(gateDecision, .skip(.torrentStaging))

        // SweepPlanner preview ignores staging directory completely.
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let planner = SweepPlanner(
            safetyGate: gate,
            mover: mover,
            metadataStore: SourceMetadataStore(storageURL: support.appendingPathComponent("meta.json"))
        )
        let plan = await planner.preview(in: downloads)
        XCTAssertTrue(plan.items.isEmpty)

        // Direct ExclusiveMover calls must refuse and write nothing to UndoJournal.
        let destDir = downloads.appendingPathComponent("Installers", isDirectory: true)
        do {
            _ = try await mover.move(sourceURL: stagedFile, toDirectory: destDir, reason: "test")
            XCTFail("Expected ExclusiveMover to reject staged torrent file")
        } catch let error as MoverError {
            XCTAssertEqual(error, .torrentStagingExcluded(stagedFile))
        }
        let entries = try await journal.entries()
        XCTAssertTrue(entries.isEmpty, "UndoJournal must remain untouched for staged torrents")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
    }

    func testAppSupportAndRegisteredCustomStagingDirectoriesAreExcluded() async throws {
        let appSupportStaging = TorrentStagingPaths.defaultStagingRoot(applicationSupportDirectory: support)
        let appSupportTaskFile = TorrentStagingPaths
            .taskStagingDirectory(under: appSupportStaging, taskID: UUID())
            .appendingPathComponent("dataset.tar.gz")
        try FileManager.default.createDirectory(at: appSupportTaskFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("chunk".utf8).write(to: appSupportTaskFile)

        XCTAssertTrue(TorrentStagingGuard.isTorrentStagingPath(appSupportTaskFile))

        // Custom registered staging directory.
        let customStaging = root.appendingPathComponent("CustomActivePeerCache", isDirectory: true)
        try FileManager.default.createDirectory(at: customStaging, withIntermediateDirectories: true)
        let customFile = customStaging.appendingPathComponent("video.mkv")
        try Data("partial".utf8).write(to: customFile)

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        await gate.registerTorrentStagingDirectory(customStaging)

        let decision = await gate.evaluateOnce(url: customFile, in: customStaging)
        XCTAssertEqual(decision, .skip(.torrentStaging))

        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        do {
            _ = try await mover.move(
                sourceURL: customFile,
                toDirectory: customStaging.appendingPathComponent("Videos", isDirectory: true),
                reason: "test"
            )
            XCTFail("Expected ExclusiveMover to reject custom registered staging path")
        } catch let error as MoverError {
            XCTAssertEqual(error, .torrentStagingExcluded(customFile))
        }
        let entries = try await journal.entries()
        XCTAssertTrue(entries.isEmpty)
    }

    func testTorrentPartMarkerAndSiblingAreBlockedUntilHandoff() async throws {
        let partialFile = downloads.appendingPathComponent("movie.mkv.torrentpart")
        let targetFile = downloads.appendingPathComponent("movie.mkv")
        try Data("incomplete-pieces".utf8).write(to: partialFile)
        try Data("preallocated-target".utf8).write(to: targetFile)

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let partialDecision = await gate.evaluateOnce(url: partialFile, in: downloads)
        XCTAssertEqual(partialDecision, .wait(.partialExtension))

        let siblingDecision = await gate.evaluateOnce(url: targetFile, in: downloads)
        XCTAssertEqual(siblingDecision, .wait(.partialSibling))

        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let videosDir = downloads.appendingPathComponent("Videos", isDirectory: true)

        do {
            _ = try await mover.move(sourceURL: partialFile, toDirectory: videosDir, reason: "test")
            XCTFail("Expected .torrentpart file to be rejected by ExclusiveMover")
        } catch let error as MoverError {
            XCTAssertEqual(error, .torrentStagingExcluded(partialFile))
        }

        do {
            _ = try await mover.move(sourceURL: targetFile, toDirectory: videosDir, reason: "test")
            XCTFail("Expected file with .torrentpart sibling to be rejected by ExclusiveMover")
        } catch let error as MoverError {
            XCTAssertEqual(error, .torrentStagingExcluded(targetFile))
        }

        let journalBeforeHandoff = try await journal.entries()
        XCTAssertTrue(journalBeforeHandoff.isEmpty)

        // Simulate 100% completion handoff: .torrentpart marker removed.
        try FileManager.default.removeItem(at: partialFile)

        let readyDecision = await gate.evaluateOnce(url: targetFile, in: downloads)
        guard case .ready = readyDecision else {
            return XCTFail("Expected file to become ready after handoff, got \(readyDecision)")
        }

        let outcome = try await mover.move(sourceURL: targetFile, toDirectory: videosDir, reason: "handoff-sort")
        guard case .moved(let result) = outcome else {
            return XCTFail("Expected completed handoff file to move cleanly, got \(outcome)")
        }
        XCTAssertEqual(result.destinationURL.lastPathComponent, "movie.mkv")
        let journalAfterHandoff = try await journal.entries()
        XCTAssertEqual(journalAfterHandoff.count, 1)
    }

    @MainActor
    func testTorrentManagerRegistersStagingAndHandsOffOnlyWhen100PercentVerified() async throws {
        let stagingRoot = support.appendingPathComponent("TorrentsStaging", isDirectory: true)
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let mockEngine = MockTorrentEngine(stagingRoot: stagingRoot)
        let manager = TorrentManager(
            engine: mockEngine,
            stagingRoot: stagingRoot,
            defaultDestinationDirectory: downloads,
            safetyGate: gate
        )
        manager.start()
        defer { manager.stop() }

        let magnet = "magnet:?xt=urn:btih:\(String(repeating: "c", count: 40))&dn=Release.iso"
        let task = try await manager.addMagnet(magnet)

        // Yield briefly so the staging registration task completes on SafetyGate.
        try await Task.sleep(nanoseconds: 50_000_000)
        let isProtected = await gate.isInTorrentStagingDirectory(task.stagingDirectory.appendingPathComponent("Release.iso"))
        XCTAssertTrue(isProtected)

        // Write a partial payload while downloading: handoff must NOT happen.
        let stagedPayload = task.stagingDirectory.appendingPathComponent("Release.iso")
        try Data("partial-bytes".utf8).write(to: stagedPayload)
        try await mockEngine.updateTask(
            id: task.id,
            state: .downloading,
            pieceProgress: TorrentPieceProgress(totalPieces: 10, verifiedPieces: 5),
            downloadedBytes: 500,
            totalBytes: 1000
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(manager.handedOffTaskIDs.contains(task.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("Release.iso").path))

        // Even if state says .completed with 9/10 pieces, handoff must NOT happen.
        try await mockEngine.updateTask(
            id: task.id,
            state: .completed,
            pieceProgress: TorrentPieceProgress(totalPieces: 10, verifiedPieces: 9)
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(manager.handedOffTaskIDs.contains(task.id))

        // Place an existing colliding file in Downloads to verify non-overwriting handoff.
        let existing = downloads.appendingPathComponent("Release.iso")
        try Data("existing-user-file".utf8).write(to: existing)

        // Now complete 100% verified pieces -> automatic handoff moves safely to "Release (2).iso".
        try await mockEngine.simulateCompletion(
            id: task.id,
            payloadFileName: "Release.iso",
            payloadData: Data("verified-100-percent".utf8)
        )

        for _ in 0..<20 where !manager.handedOffTaskIDs.contains(task.id) {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(manager.handedOffTaskIDs.contains(task.id))
        let handedOff = manager.handedOffPaths[task.id] ?? []
        XCTAssertEqual(handedOff.count, 1)
        XCTAssertEqual(handedOff[0].lastPathComponent, "Release (2).iso")
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing-user-file".utf8))
        XCTAssertEqual(try Data(contentsOf: handedOff[0]), Data("verified-100-percent".utf8))

        // SafetyGate should now treat the handed-off file as ready with download evidence.
        let decision = await gate.evaluateOnce(url: handedOff[0], in: downloads)
        guard case .ready(_, let evidence) = decision else {
            return XCTFail("Expected handed-off torrent file to be ready, got \(decision)")
        }
        XCTAssertTrue(evidence.explicitlyReported)
    }

    @MainActor
    func testTorrentManagerAutoImportsNewTorrentFilesPausedAndBaselinesExisting() async throws {
        let stagingRoot = support.appendingPathComponent("TorrentsStaging", isDirectory: true)
        let engine = MockTorrentEngine(stagingRoot: stagingRoot)
        let manager = TorrentManager(
            engine: engine,
            stagingRoot: stagingRoot,
            defaultDestinationDirectory: downloads
        )
        manager.start()
        defer { manager.stop() }

        // A .torrent already sitting in Downloads when watching begins is
        // baselined, not imported.
        let existingURL = downloads.appendingPathComponent("existing.torrent")
        try makeSingleFileTorrentData(name: "existing.iso").write(to: existingURL)
        manager.setAutoImportRoots([downloads])
        _ = await manager.importNewTorrentFiles()
        XCTAssertTrue(manager.tasks.isEmpty)

        // An incomplete/corrupt .torrent is ignored.
        let partialURL = downloads.appendingPathComponent("partial.torrent")
        try Data("d8:announce".utf8).write(to: partialURL)

        // A newly finished .torrent is picked up automatically, paused.
        let newURL = downloads.appendingPathComponent("new-release.torrent")
        try makeSingleFileTorrentData(name: "new-release.iso").write(to: newURL)
        _ = await manager.importNewTorrentFiles()
        for _ in 0..<40 where manager.tasks.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(manager.tasks.count, 1)
        XCTAssertEqual(manager.tasks.first?.name, "new-release.iso")
        XCTAssertEqual(manager.tasks.first?.state, .paused)

        // A second scan does not duplicate the import.
        _ = await manager.importNewTorrentFiles()
        XCTAssertEqual(manager.tasks.count, 1)

        // The user can start it explicitly.
        guard let taskID = manager.tasks.first?.id else { return XCTFail("Expected imported task") }
        await manager.resume(id: taskID)
        for _ in 0..<40 where manager.tasks.first?.state != .downloading {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(manager.tasks.first?.state, .downloading)
    }

    @MainActor
    func testTorrentManagerMapsMissingHelperAndHandoffFailureRetry() async throws {
        let stagingRoot = support.appendingPathComponent("TorrentsStaging", isDirectory: true)
        let missingEngine = SubprocessTorrentEngine(
            helperExecutableURL: root.appendingPathComponent("missing-holen-torrentd"),
            stagingRoot: stagingRoot
        )
        let unavailableManager = TorrentManager(
            engine: missingEngine,
            stagingRoot: stagingRoot,
            defaultDestinationDirectory: downloads
        )
        await unavailableManager.refreshHelperAvailability()
        XCTAssertFalse(unavailableManager.isHelperAvailable)
        XCTAssertTrue(unavailableManager.diagnosticsText().contains("missing-holen-torrentd"))

        let mockEngine = MockTorrentEngine(stagingRoot: stagingRoot)
        let manager = TorrentManager(
            engine: mockEngine,
            stagingRoot: stagingRoot,
            defaultDestinationDirectory: downloads
        )
        manager.start()
        defer { manager.stop() }

        // Place a regular file where the destination directory should be so handoff fails cleanly.
        let blockedDestination = root.appendingPathComponent("BlockedDestFile")
        try Data("not-a-directory".utf8).write(to: blockedDestination)
        let magnet = "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))&dn=Retry.iso"
        let task = try await mockEngine.addMagnet(magnet, destinationDirectory: blockedDestination, startPaused: false)
        try await mockEngine.simulateCompletion(id: task.id, payloadFileName: "Retry.iso", payloadData: Data("payload".utf8))

        for _ in 0..<20 where manager.tasks.first(where: { $0.id == task.id })?.state != .failed {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let failedTask = manager.tasks.first(where: { $0.id == task.id })
        XCTAssertEqual(failedTask?.state, .failed)
        XCTAssertEqual(failedTask?.resolvedFailureReason, .handoffFailed)
        XCTAssertFalse(manager.handedOffTaskIDs.contains(task.id))

        // Unblock destination and retry handoff.
        try FileManager.default.removeItem(at: blockedDestination)
        await manager.retry(id: task.id)
        XCTAssertTrue(manager.handedOffTaskIDs.contains(task.id))
        XCTAssertEqual(manager.handedOffPaths[task.id]?.first?.lastPathComponent, "Retry.iso")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blockedDestination.appendingPathComponent("Retry.iso").path))
    }

    private func makeSingleFileTorrentData(name: String) -> Data {
        let announce = "https://tracker.example.com/announce"
        var data = Data("d8:announce\(announce.utf8.count):\(announce)4:infod".utf8)
        data.append(Data("6:lengthi32768e".utf8))
        data.append(Data("4:name\(name.utf8.count):\(name)".utf8))
        data.append(Data("12:piece lengthi16384e".utf8))
        data.append(Data("6:pieces40:".utf8))
        data.append(Data(repeating: 0x44, count: 40))
        data.append(Data("ee".utf8))
        return data
    }
}
