import Foundation
import XCTest
@testable import MDMCore
@testable import StowOrganizer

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
}
