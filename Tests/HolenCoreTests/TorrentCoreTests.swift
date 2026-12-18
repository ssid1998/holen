import Foundation
import XCTest
@testable import HolenCore

final class TorrentCoreTests: XCTestCase {

    // MARK: - Magnet Validation

    func testValidV1HexMagnetNormalizesAndExtractsFields() throws {
        let hex = "0123456789ABCDEF0123456789ABCDEF01234567"
        let uri = "magnet:?xt=urn:btih:\(hex)&dn=Ubuntu+24.04.iso&tr=https%3A%2F%2Ftracker.example.com%2Fannounce&tr=udp%3A%2F%2Ftracker.example.org%3A6969&tr=https%3A%2F%2Ftracker.example.com%2Fannounce&xl=1048576"

        let validated = try TorrentValidator.validateMagnet(uri)
        XCTAssertEqual(validated.infoHash, .v1(hex.lowercased()))
        XCTAssertEqual(validated.displayName, "Ubuntu+24.04.iso")
        XCTAssertEqual(validated.trackers.count, 2)
        XCTAssertEqual(validated.exactLength, 1_048_576)
    }

    func testValidV1Base32MagnetDecodesToHex() throws {
        // 32 'A' chars in RFC 4648 Base32 decode to 20 zero bytes -> 40 '0' hex chars.
        let base32Zero = String(repeating: "A", count: 32)
        let uri = "magnet:?xt=urn:btih:\(base32Zero)&dn=Sample"

        let validated = try TorrentValidator.validateMagnet(uri)
        XCTAssertEqual(validated.infoHash, .v1(String(repeating: "0", count: 40)))
    }

    func testValidV2MultihashMagnet() throws {
        let v2Hex = String(repeating: "ab", count: 32)
        let uri = "magnet:?xt=urn:btmh:1220\(v2Hex)"

        let validated = try TorrentValidator.validateMagnet(uri)
        XCTAssertEqual(validated.infoHash, .v2(v2Hex))
    }

    func testInvalidMagnetsAreRejected() {
        XCTAssertThrowsError(try TorrentValidator.validateMagnet("https://example.com/file.torrent")) { error in
            XCTAssertEqual(error as? TorrentValidationError, .invalidMagnetScheme)
        }
        XCTAssertThrowsError(try TorrentValidator.validateMagnet("magnet:?dn=NoHash")) { error in
            XCTAssertEqual(error as? TorrentValidationError, .missingExactTopic)
        }
        XCTAssertThrowsError(try TorrentValidator.validateMagnet("magnet:?xt=urn:btih:short")) { error in
            XCTAssertEqual(error as? TorrentValidationError, .invalidInfoHash("urn:btih:short"))
        }
        XCTAssertThrowsError(
            try TorrentValidator.validateMagnet("magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))&tr=file:///etc/passwd")
        ) { error in
            XCTAssertEqual(error as? TorrentValidationError, .invalidTrackerURL("file:///etc/passwd"))
        }
    }

    // MARK: - .torrent Metadata Validation

    func testValidSingleFileTorrentMetadata() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pieces = Data(repeating: 0x42, count: 60) // 3 pieces * 20 bytes
        let bencode = makeSingleFileTorrent(
            announce: "https://tracker.example.com/announce",
            name: "debian.iso",
            pieceLength: 262_144,
            length: 700_000,
            pieces: pieces,
            isPrivate: true
        )
        let fileURL = tempDir.appendingPathComponent("debian.torrent")
        try bencode.write(to: fileURL)

        let meta = try TorrentValidator.validateTorrentFile(at: fileURL)
        XCTAssertEqual(meta.name, "debian.iso")
        XCTAssertEqual(meta.pieceLength, 262_144)
        XCTAssertEqual(meta.pieceCount, 3)
        XCTAssertEqual(meta.totalLength, 700_000)
        XCTAssertEqual(meta.fileCount, 1)
        XCTAssertFalse(meta.isMultiFile)
        XCTAssertTrue(meta.isPrivate)
        XCTAssertEqual(meta.trackers.map(\.absoluteString), ["https://tracker.example.com/announce"])
    }

    func testValidMultiFileTorrentMetadata() throws {
        let pieces = Data(repeating: 0x11, count: 40) // 2 pieces
        var raw = Data("d8:announce31:udp://tracker.example.org:6969/4:infod5:filesl".utf8)
        raw.append(Data("d6:lengthi1024e4:pathl9:README.mdee".utf8))
        raw.append(Data("d6:lengthi2048e4:pathl4:docs9:guide.pdfee".utf8))
        raw.append(Data("e4:name11:SamplePack112:piece lengthi16384e6:pieces40:".utf8))
        raw.append(pieces)
        raw.append(Data("ee".utf8))

        let meta = try TorrentValidator.validateTorrentData(raw)
        XCTAssertEqual(meta.name, "SamplePack1")
        XCTAssertTrue(meta.isMultiFile)
        XCTAssertEqual(meta.fileCount, 2)
        XCTAssertEqual(meta.totalLength, 3072)
        XCTAssertEqual(meta.pieceCount, 2)
    }

    func testInvalidTorrentDataAndPathTraversalAreRejected() throws {
        XCTAssertThrowsError(try TorrentValidator.validateTorrentData(Data())) { error in
            XCTAssertEqual(error as? TorrentValidationError, .emptyTorrentFile)
        }
        XCTAssertThrowsError(try TorrentValidator.validateTorrentData(Data("not-bencode".utf8))) { error in
            guard case .malformedBencode = error as? TorrentValidationError else {
                return XCTFail("Expected malformedBencode, got \(error)")
            }
        }

        // Bad pieces length (19 bytes, not multiple of 20).
        let badPieces = makeSingleFileTorrent(
            announce: "https://tracker.example.com/announce",
            name: "bad.iso",
            pieceLength: 16384,
            length: 1024,
            pieces: Data(repeating: 0, count: 19),
            isPrivate: false
        )
        XCTAssertThrowsError(try TorrentValidator.validateTorrentData(badPieces)) { error in
            XCTAssertEqual(error as? TorrentValidationError, .invalidPiecesLength)
        }

        // Path traversal in torrent name.
        let traversal = makeSingleFileTorrent(
            announce: "https://tracker.example.com/announce",
            name: "../escape.sh",
            pieceLength: 16384,
            length: 1024,
            pieces: Data(repeating: 0, count: 20),
            isPrivate: false
        )
        XCTAssertThrowsError(try TorrentValidator.validateTorrentData(traversal)) { error in
            XCTAssertEqual(error as? TorrentValidationError, .invalidName("../escape.sh"))
        }
    }

    // MARK: - 8-Segment Piece Progress Mapping

    func testEmptyPieceProgressMapsToEightZeroSegments() {
        let bins = TorrentPieceProgress.empty.inspectorSegments()
        XCTAssertEqual(bins.count, 8)
        XCTAssertTrue(bins.allSatisfy { $0.fraction == 0 && $0.totalCount == 0 })
    }

    func testBitfieldMapsExactPieceRangesToEightSegments() {
        // 16 pieces -> 2 pieces per bin.
        // Bin 0: [true, true] -> 1.0
        // Bin 1: [true, false] -> 0.5
        // Bin 2..6: [false, false] -> 0.0
        // Bin 7: [false, true] -> 0.5
        var bitfield = Array(repeating: false, count: 16)
        bitfield[0] = true
        bitfield[1] = true
        bitfield[2] = true
        bitfield[15] = true

        let progress = TorrentPieceProgress(totalPieces: 16, verifiedPieces: 0, verifiedBitfield: bitfield)
        XCTAssertEqual(progress.verifiedPieces, 4)
        XCTAssertEqual(progress.overallFraction, 0.25, accuracy: 0.0001)
        XCTAssertFalse(progress.isComplete)

        let bins = progress.inspectorSegments(count: 8)
        XCTAssertEqual(bins.count, 8)
        XCTAssertEqual(bins[0].pieceRange, 0..<2)
        XCTAssertEqual(bins[0].fraction, 1.0, accuracy: 0.0001)
        XCTAssertEqual(bins[1].pieceRange, 2..<4)
        XCTAssertEqual(bins[1].fraction, 0.5, accuracy: 0.0001)
        XCTAssertEqual(bins[4].fraction, 0.0, accuracy: 0.0001)
        XCTAssertEqual(bins[7].pieceRange, 14..<16)
        XCTAssertEqual(bins[7].fraction, 0.5, accuracy: 0.0001)

        let holenSegments = progress.projectedHolenSegments(totalBytes: 1600, count: 8)
        XCTAssertEqual(holenSegments.count, 8)
        XCTAssertEqual(holenSegments[0], Segment(start: 0, end: 199, received: 200))
        XCTAssertEqual(holenSegments[1], Segment(start: 200, end: 399, received: 100))
        XCTAssertEqual(holenSegments[7], Segment(start: 1400, end: 1599, received: 100))
    }

    func testNonDivisiblePieceCountCoversFullRangeWithoutGaps() {
        let progress = TorrentPieceProgress(totalPieces: 100, verifiedPieces: 50)
        let bins = progress.inspectorSegments(count: 8)

        XCTAssertEqual(bins.count, 8)
        XCTAssertEqual(bins.first?.pieceRange.lowerBound, 0)
        XCTAssertEqual(bins.last?.pieceRange.upperBound, 100)
        XCTAssertEqual(bins.reduce(0) { $0 + $1.totalCount }, 100)
        XCTAssertEqual(bins.reduce(0) { $0 + $1.verifiedCount }, 50)
        for idx in 1..<bins.count {
            XCTAssertEqual(bins[idx - 1].pieceRange.upperBound, bins[idx].pieceRange.lowerBound)
        }
    }

    func testSmallTorrentWithFewerThanEightPiecesMapsCleanly() {
        let halfDone = TorrentPieceProgress(totalPieces: 2, verifiedPieces: 1, verifiedBitfield: [true, false])
        XCTAssertEqual(halfDone.segmentFillFractions(count: 8), [1, 1, 1, 1, 0, 0, 0, 0])

        let allDone = TorrentPieceProgress(totalPieces: 2, verifiedPieces: 2, verifiedBitfield: [true, true])
        XCTAssertEqual(allDone.segmentFillFractions(count: 8), Array(repeating: 1.0, count: 8))
        XCTAssertTrue(allDone.isComplete)
    }

    func testTaskHandoffRequiresCompletedStateAndVerifiedPieces() {
        let staging = URL(fileURLWithPath: "/tmp/.holen-torrents-staging/task-1")
        let dest = URL(fileURLWithPath: "/tmp/Downloads")
        let partialTask = TorrentTask(
            name: "archive.tar",
            source: .magnet("magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))"),
            state: .downloading,
            pieceProgress: TorrentPieceProgress(totalPieces: 10, verifiedPieces: 9),
            stagingDirectory: staging,
            destinationDirectory: dest
        )
        XCTAssertFalse(partialTask.isReadyForHandoff)

        let completeButUnverified = TorrentTask(
            name: "archive.tar",
            source: partialTask.source,
            state: .completed,
            pieceProgress: TorrentPieceProgress(totalPieces: 10, verifiedPieces: 9),
            stagingDirectory: staging,
            destinationDirectory: dest
        )
        XCTAssertFalse(completeButUnverified.isReadyForHandoff)

        let verifiedSeeding = TorrentTask(
            name: "archive.tar",
            source: partialTask.source,
            state: .seeding,
            pieceProgress: TorrentPieceProgress(totalPieces: 10, verifiedPieces: 10),
            stagingDirectory: staging,
            destinationDirectory: dest
        )
        XCTAssertTrue(verifiedSeeding.isReadyForHandoff)
    }

    // MARK: - SubprocessTorrentEngine & MockTorrentEngine

    func testSubprocessEngineReportsCleanErrorWhenHelperIsMissing() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentSubprocessMissing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingHelper = tempDir.appendingPathComponent("holen-torrentd")
        let engine = SubprocessTorrentEngine(
            helperExecutableURL: missingHelper,
            stagingRoot: tempDir.appendingPathComponent("TorrentsStaging", isDirectory: true)
        )

        let available = await engine.isHelperAvailable
        XCTAssertFalse(available)

        // Invalid magnet fails validation before touching the missing helper.
        do {
            _ = try await engine.addMagnet("not-a-magnet", destinationDirectory: tempDir, startPaused: false)
            XCTFail("Expected validationFailed")
        } catch let error as TorrentEngineError {
            XCTAssertEqual(error, .validationFailed(.invalidMagnetScheme))
        }

        // Valid magnet reports clean engineUnavailable error.
        let magnet = "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))&dn=Demo.iso"
        do {
            _ = try await engine.addMagnet(magnet, destinationDirectory: tempDir, startPaused: false)
            XCTFail("Expected engineUnavailable")
        } catch let error as TorrentEngineError {
            guard case .engineUnavailable(let message) = error else {
                return XCTFail("Expected engineUnavailable, got \(error)")
            }
            XCTAssertTrue(message.contains("holen-torrentd"))
        }
    }

    func testSubprocessEngineJSONLinesIPCRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentSubprocessIPC-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("mock_torrentd.py")
        let script = """
        import json, sys, datetime
        tasks = {}
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            rid = req["requestID"]
            cmd = req["command"]
            now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            if cmd == "add_magnet":
                tid = req["taskID"]
                task = {
                    "id": tid,
                    "infoHash": "a" * 40,
                    "name": "IPC-Ubuntu.iso",
                    "source": {"magnet": {"_0": req["magnetURI"]}},
                    "state": "paused" if req.get("startPaused") else "downloading",
                    "pieceProgress": {"totalPieces": 8, "verifiedPieces": 2},
                    "totalBytes": 8000,
                    "downloadedBytes": 2000,
                    "uploadedBytes": 0,
                    "downloadBytesPerSecond": 500,
                    "uploadBytesPerSecond": 0,
                    "connectedPeers": 3,
                    "connectedSeeds": 1,
                    "stagingDirectory": "file://" + req["stagingDirectory"],
                    "destinationDirectory": "file://" + req["destinationDirectory"],
                    "addedAt": now
                }
                tasks[tid] = task
                print(json.dumps({"type": "response", "requestID": rid, "ok": True, "task": task}), flush=True)
            elif cmd == "pause":
                tid = req["taskID"]
                tasks[tid]["state"] = "paused"
                tasks[tid]["downloadBytesPerSecond"] = 0
                print(json.dumps({"type": "response", "requestID": rid, "ok": True, "task": tasks[tid]}), flush=True)
            elif cmd == "resume":
                tid = req["taskID"]
                tasks[tid]["state"] = "downloading"
                print(json.dumps({"type": "response", "requestID": rid, "ok": True, "task": tasks[tid]}), flush=True)
            elif cmd == "remove":
                tid = req["taskID"]
                tasks.pop(tid, None)
                print(json.dumps({"type": "response", "requestID": rid, "ok": True}), flush=True)
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let stagingRoot = tempDir.appendingPathComponent("TorrentsStaging", isDirectory: true)
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

        let engine = SubprocessTorrentEngine(
            helperExecutableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            helperArguments: ["-u", scriptURL.path],
            stagingRoot: stagingRoot
        )
        defer { Task { await engine.stop() } }

        let magnet = "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))&dn=IPC-Ubuntu.iso"
        let added = try await engine.addMagnet(magnet, destinationDirectory: downloadsDir, startPaused: false)
        XCTAssertEqual(added.name, "IPC-Ubuntu.iso")
        XCTAssertEqual(added.state, .downloading)
        XCTAssertEqual(added.pieceProgress.verifiedPieces, 2)

        try await engine.pause(id: added.id)
        try await engine.resume(id: added.id)

        // startPaused is forwarded to the helper and yields a paused task.
        let pausedMagnet = "magnet:?xt=urn:btih:\(String(repeating: "b", count: 40))&dn=IPC-Paused.iso"
        let pausedAdded = try await engine.addMagnet(pausedMagnet, destinationDirectory: downloadsDir, startPaused: true)
        XCTAssertEqual(pausedAdded.state, .paused)
        try await engine.resume(id: pausedAdded.id)
        try await engine.remove(id: pausedAdded.id, deleteData: false)

        try await engine.remove(id: added.id, deleteData: false)
        await engine.stop()
    }

    func testMockTorrentEngineLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MockTorrentEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = MockTorrentEngine(stagingRoot: tempDir.appendingPathComponent("TorrentsStaging", isDirectory: true))
        let magnet = "magnet:?xt=urn:btih:\(String(repeating: "b", count: 40))&dn=MockPack.zip&xl=4096"
        let task = try await engine.addMagnet(magnet, destinationDirectory: tempDir, startPaused: false)
        XCTAssertEqual(task.name, "MockPack.zip")
        XCTAssertEqual(task.state, .fetchingMetadata)

        // Duplicate info hash is rejected.
        do {
            _ = try await engine.addMagnet(magnet, destinationDirectory: tempDir, startPaused: false)
            XCTFail("Expected duplicateInfoHash")
        } catch let error as TorrentEngineError {
            XCTAssertEqual(error, .duplicateInfoHash(String(repeating: "b", count: 40)))
        }

        try await engine.pause(id: task.id)
        let paused = await engine.currentTasks().first
        XCTAssertEqual(paused?.state, .paused)

        try await engine.resume(id: task.id)
        let resumed = await engine.currentTasks().first
        XCTAssertEqual(resumed?.state, .downloading)

        try await engine.remove(id: task.id, deleteData: true)
        let remaining = await engine.currentTasks()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: task.stagingDirectory.path))
    }

    func testMockTorrentEngineTorrentFileCanStartPaused() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MockTorrentPaused-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = MockTorrentEngine(stagingRoot: tempDir.appendingPathComponent("TorrentsStaging", isDirectory: true))
        let fileURL = tempDir.appendingPathComponent("paused-release.torrent")
        try makeSingleFileTorrent(
            announce: "https://tracker.example.com/announce",
            name: "paused.iso",
            pieceLength: 16_384,
            length: 32_768,
            pieces: Data(repeating: 0x33, count: 40),
            isPrivate: false
        ).write(to: fileURL)

        let task = try await engine.addTorrentFile(fileURL, destinationDirectory: tempDir, startPaused: true)
        XCTAssertEqual(task.name, "paused.iso")
        XCTAssertEqual(task.state, .paused)
        XCTAssertEqual(task.pieceProgress.totalPieces, 2)

        try await engine.resume(id: task.id)
        let resumedTasks = await engine.currentTasks()
        XCTAssertEqual(resumedTasks.first { $0.id == task.id }?.state, .downloading)
    }

    func testNamedFailureReasonsAndMissingHelperDiagnostics() async throws {
        XCTAssertEqual(TorrentFailureReason.infer(from: "Piece hash mismatch"), .checkingFailed)
        XCTAssertEqual(TorrentFailureReason.infer(from: "Stalled with no peers on tracker"), .stalledNoPeers)
        XCTAssertEqual(TorrentFailureReason.infer(from: "No space left on disk (ENOSPC)"), .diskFull)
        XCTAssertEqual(TorrentFailureReason.infer(from: "Handoff rename failed"), .handoffFailed)

        XCTAssertEqual(TorrentFailureReason.checkingFailed.displayText, "Checking failed")
        XCTAssertEqual(TorrentFailureReason.stalledNoPeers.displayText, "Stalled · no peers")
        XCTAssertEqual(TorrentFailureReason.diskFull.displayText, "Disk full")
        XCTAssertEqual(TorrentFailureReason.handoffFailed.displayText, "Handoff failed")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentDiag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let task = TorrentTask(
            name: "broken.iso",
            source: .magnet("magnet:?xt=urn:btih:\(String(repeating: "d", count: 40))"),
            state: .failed,
            pieceProgress: TorrentPieceProgress(totalPieces: 4, verifiedPieces: 4),
            stagingDirectory: tempDir,
            destinationDirectory: tempDir,
            errorMessage: "No space left on disk"
        )
        XCTAssertEqual(task.resolvedFailureReason, .diskFull)
        XCTAssertFalse(task.isReadyForHandoff)

        let engine = SubprocessTorrentEngine(
            helperExecutableURL: tempDir.appendingPathComponent("holen-torrentd"),
            stagingRoot: tempDir.appendingPathComponent("TorrentsStaging", isDirectory: true)
        )
        let available = await engine.isHelperAvailable
        let diagnostics = await engine.diagnosticsSummary
        XCTAssertFalse(available)
        XCTAssertTrue(diagnostics.contains("holen-torrentd"))
        XCTAssertTrue(diagnostics.contains("Installed & executable: no"))
    }

    // MARK: - Helpers

    private func makeSingleFileTorrent(
        announce: String,
        name: String,
        pieceLength: Int64,
        length: Int64,
        pieces: Data,
        isPrivate: Bool
    ) -> Data {
        var data = Data("d8:announce\(announce.utf8.count):\(announce)4:infod".utf8)
        data.append(Data("6:lengthi\(length)e".utf8))
        data.append(Data("4:name\(name.utf8.count):\(name)".utf8))
        data.append(Data("12:piece lengthi\(pieceLength)e".utf8))
        data.append(Data("6:pieces\(pieces.count):".utf8))
        data.append(pieces)
        if isPrivate {
            data.append(Data("7:privatei1e".utf8))
        }
        data.append(Data("ee".utf8))
        return data
    }
}
