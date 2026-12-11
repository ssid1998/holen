import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import StowOrganizer

private final class TempSandbox {
    let root: URL
    let downloads: URL
    let support: URL
    let recent: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("StowOrganizerTests-\(UUID().uuidString)")
        self.root = base
        self.downloads = base.appendingPathComponent("Downloads")
        self.support = base.appendingPathComponent("Support")
        self.recent = base.appendingPathComponent("Recent")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    func cleanup() {
        // Clear any uchg flags before deleting temp directories.
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let item as URL in enumerator {
                _ = chflags(item.path, 0)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func writeFile(in dir: URL? = nil, name: String, contents: String = "sample-payload") throws -> URL {
        let targetDir = dir ?? downloads
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let url = targetDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

final class FS01_PartialExtensionsTests: XCTestCase {
    func testPartialExtensionsAndBundlesAreDeferred() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))

        for ext in ["crdownload", "download", "part", "tmp", "opdownload", "aria2"] {
            let file = try sandbox.writeFile(name: "movie.\(ext)", contents: "partial")
            let decision = await gate.evaluateOnce(url: file, in: sandbox.downloads)
            XCTAssertEqual(decision, .wait(.partialExtension), "Expected wait for .\(ext)")
        }

        // Safari .download bundle directory
        let safariBundle = sandbox.downloads.appendingPathComponent("Installer.dmg.download")
        try FileManager.default.createDirectory(at: safariBundle, withIntermediateDirectories: true)
        try sandbox.writeFile(in: safariBundle, name: "Installer.dmg", contents: "chunk")
        let bundleDecision = await gate.evaluateOnce(url: safariBundle, in: sandbox.downloads)
        XCTAssertEqual(bundleDecision, .wait(.partialExtension))
    }

    func testPartialSiblingDefersCompletedFileUntilRemoved() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))

        let mainFile = try sandbox.writeFile(name: "archive.zip", contents: "zip-bytes")
        let sibling = try sandbox.writeFile(name: "archive.zip.part", contents: "part-bytes")

        let whileSiblingExists = await gate.evaluateOnce(url: mainFile, in: sandbox.downloads)
        XCTAssertEqual(whileSiblingExists, .wait(.partialSibling))

        try FileManager.default.removeItem(at: sibling)
        let afterRemoved = await gate.evaluateOnce(url: mainFile, in: sandbox.downloads)
        guard case .ready = afterRemoved else {
            return XCTFail("Expected ready after sibling removed, got \(afterRemoved)")
        }
    }
}

final class FS02_LocksAndCooldownTests: XCTestCase {
    func testDefaultThresholdsMatchSpec() {
        let defaults = SafetyGateConfiguration()
        XCTAssertEqual(defaults.knownDownloadCooldown, 5.0)
        XCTAssertEqual(defaults.noEvidenceCooldown, 120.0)
        XCTAssertEqual(defaults.stabilityInterval, 1.5)
        XCTAssertEqual(defaults.stabilitySamples, 2)
    }

    func testOpenFileHandleAndSubprocessFlockAreDetected() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))

        let file = try sandbox.writeFile(name: "export.csv", contents: "col1,col2\n")

        // 1. Open write FD inside process detected by libproc proc_listpidspath.
        let handle = try FileHandle(forUpdating: file)
        let openDecision = await gate.evaluateOnce(url: file, in: sandbox.downloads)
        guard case .wait(.openFileHandle(let pids)) = openDecision else {
            try? handle.close()
            return XCTFail("Expected openFileHandle wait, got \(openDecision)")
        }
        XCTAssertTrue(pids.contains(getpid()))
        try handle.close()

        // 2. Subprocess holding an exclusive flock while writing chunks.
        let lockReadyPipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            path = sys.argv[1]
            with open(path, 'r+b') as f:
                fcntl.flock(f.fileno(), fcntl.LOCK_EX)
                os.write(1, b'LOCKED\\n')
                f.seek(0, os.SEEK_END)
                f.write(b'row1\\n')
                f.flush()
                time.sleep(0.5)
                f.write(b'row2\\n')
                f.flush()
            """,
            file.path,
        ]
        proc.standardOutput = lockReadyPipe
        try proc.run()
        _ = lockReadyPipe.fileHandleForReading.readData(ofLength: 7)

        XCTAssertTrue(SafetyGate.isFileLocked(atPath: file.path), "Expected flock probe to see subprocess lock")
        let whileProcRuns = await gate.evaluateOnce(url: file, in: sandbox.downloads)
        guard case .wait = whileProcRuns else {
            proc.waitUntilExit()
            return XCTFail("Expected wait while subprocess holds file, got \(whileProcRuns)")
        }

        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertFalse(SafetyGate.isFileLocked(atPath: file.path))

        let afterClose = await gate.evaluateOnce(url: file, in: sandbox.downloads)
        guard case .ready = afterClose else {
            return XCTFail("Expected ready after lock release, got \(afterClose)")
        }
    }

    func testCooldownDistinguishesEvidenceVsNoEvidenceWrites() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 5.0,
            noEvidenceCooldown: 120.0,
            stabilityInterval: 1.5,
            stabilitySamples: 2
        ))

        let scriptFile = try sandbox.writeFile(name: "script-output.csv", contents: "a,b\n1,2\n")
        let browserFile = try sandbox.writeFile(name: "browser-download.pdf", contents: "%PDF-1.4")
        try ExtendedAttributes.set(
            ExtendedAttributes.quarantineKey,
            data: Data("0081;65f00000;Google Chrome;UUID-123".utf8),
            at: browserFile
        )
        try ExtendedAttributes.set(
            ExtendedAttributes.whereFromsKey,
            data: try PropertyListSerialization.data(
                fromPropertyList: ["https://example.com/browser-download.pdf"],
                format: .binary,
                options: 0
            ),
            at: browserFile
        )

        let (scriptFP, _) = try FileFingerprint.inspect(scriptFile)
        let (browserFP, _) = try FileFingerprint.inspect(browserFile)
        let t0 = max(scriptFP.modificationDate, browserFP.modificationDate)

        // First stability sample at t0
        let dScript0 = await gate.evaluateOnce(url: scriptFile, in: sandbox.downloads, now: t0)
        XCTAssertEqual(dScript0, .wait(.unstableSizeOrTime))
        let dBrowser0 = await gate.evaluateOnce(url: browserFile, in: sandbox.downloads, now: t0)
        XCTAssertEqual(dBrowser0, .wait(.unstableSizeOrTime))

        // At t0 + 2.0 s: stability satisfied (2 samples >= 1.5 s apart), both still cooling down.
        let t2 = t0.addingTimeInterval(2.0)
        if case .wait(.coolingDown(_, let hasEvidence)) = await gate.evaluateOnce(url: browserFile, in: sandbox.downloads, now: t2) {
            XCTAssertTrue(hasEvidence)
        } else {
            XCTFail("Expected browserFile to wait in 5 s cooldown at +2 s")
        }
        if case .wait(.coolingDown(_, let hasEvidence)) = await gate.evaluateOnce(url: scriptFile, in: sandbox.downloads, now: t2) {
            XCTAssertFalse(hasEvidence)
        } else {
            XCTFail("Expected scriptFile to wait in 120 s cooldown at +2 s")
        }

        // At t0 + 6.0 s: browserFile (5 s cooldown) is ready; scriptFile (120 s cooldown) still waits!
        let t6 = t0.addingTimeInterval(6.0)
        if case .ready(_, let evidence) = await gate.evaluateOnce(url: browserFile, in: sandbox.downloads, now: t6) {
            XCTAssertTrue(evidence.hasEvidence)
            XCTAssertEqual(evidence.quarantineAgent, "Google Chrome")
            XCTAssertEqual(evidence.whereFromURLs, ["https://example.com/browser-download.pdf"])
        } else {
            XCTFail("Expected browserFile ready after 5 s cooldown")
        }
        if case .wait(.coolingDown(_, let hasEvidence)) = await gate.evaluateOnce(url: scriptFile, in: sandbox.downloads, now: t6) {
            XCTAssertFalse(hasEvidence)
        } else {
            XCTFail("Expected scriptFile to still cool down at +6 s")
        }

        // At t0 + 121.0 s: scriptFile is now ready.
        let t121 = t0.addingTimeInterval(121.0)
        if case .ready(_, let evidence) = await gate.evaluateOnce(url: scriptFile, in: sandbox.downloads, now: t121) {
            XCTAssertFalse(evidence.hasEvidence)
        } else {
            XCTFail("Expected scriptFile ready after 120 s cooldown")
        }
    }

    func testAsyncStabilityWaitAndInFlightAndHold() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        // Timed adjustment for fast unit test execution (0.2 s stability interval, 0.05 s cooldown).
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0.05,
            noEvidenceCooldown: 0.05,
            stabilityInterval: 0.2,
            stabilitySamples: 2
        ))

        let file = try sandbox.writeFile(name: "fast.txt", contents: "hello")
        await gate.registerInFlight(url: file)
        let inFlightDecision = await gate.evaluateOnce(url: file, in: sandbox.downloads)
        XCTAssertEqual(inFlightDecision, .wait(.engineInFlight))
        await gate.unregisterInFlight(url: file)

        let now = Date()
        await gate.hold(url: file, duration: 60, now: now)
        if case .wait(.held) = await gate.evaluateOnce(url: file, in: sandbox.downloads, now: now) {
            // expected
        } else {
            XCTFail("Expected active hold to defer file")
        }
        await gate.releaseHold(for: file)

        let asyncDecision = await gate.evaluateWithStabilityWait(url: file, in: sandbox.downloads)
        guard case .ready = asyncDecision else {
            return XCTFail("Expected ready after async stability wait, got \(asyncDecision)")
        }
    }
}

final class FS03_ExistingSubfoldersTests: XCTestCase {
    func testPreExistingSubfoldersAreUntouchedAndRequireApproval() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let taxesDir = sandbox.downloads.appendingPathComponent("Taxes-2025")
        let nestedReceipt = try sandbox.writeFile(in: taxesDir, name: "receipt.pdf", contents: "existing-tax-pdf")
        let emptyDir = sandbox.downloads.appendingPathComponent("EmptyFolder")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        let existingDocsDir = sandbox.downloads.appendingPathComponent("Documents")
        let existingDoc = try sandbox.writeFile(in: existingDocsDir, name: "old-note.txt", contents: "keep-me")
        let incomingFile = try sandbox.writeFile(name: "new-note.txt", contents: "incoming")

        // Scope filter skips directories and nested files.
        XCTAssertEqual(ScopeFilter.inspectCandidate(taxesDir, in: sandbox.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(emptyDir, in: sandbox.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(nestedReceipt, in: sandbox.downloads), .failure(.notDirectChild))

        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)

        // Existing unmarked folder requires explicit approval.
        let unapprovedOutcome = try await mover.move(
            sourceURL: incomingFile,
            toDirectory: existingDocsDir,
            reason: "Extension .txt"
        )
        XCTAssertEqual(unapprovedOutcome, .requiresFolderApproval(folder: existingDocsDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: incomingFile.path))
        XCTAssertEqual(try String(contentsOf: existingDoc, encoding: .utf8), "keep-me")

        // After approval, incomingFile moves cleanly without touching old-note.txt.
        await mover.approveExistingFolder(existingDocsDir)
        let approvedOutcome = try await mover.move(
            sourceURL: incomingFile,
            toDirectory: existingDocsDir,
            reason: "Extension .txt"
        )
        guard case .moved(let result) = approvedOutcome else {
            return XCTFail("Expected moved outcome, got \(approvedOutcome)")
        }
        XCTAssertEqual(result.destinationURL.lastPathComponent, "new-note.txt")
        XCTAssertEqual(try String(contentsOf: existingDoc, encoding: .utf8), "keep-me")
        XCTAssertEqual(try String(contentsOf: nestedReceipt, encoding: .utf8), "existing-tax-pdf")

        // Brand-new Stow-created folder gets marked with xattr and allows subsequent moves directly.
        let archivesDir = sandbox.downloads.appendingPathComponent("Archives")
        let zip1 = try sandbox.writeFile(name: "one.zip", contents: "z1")
        let zip2 = try sandbox.writeFile(name: "two.zip", contents: "z2")
        if case .moved = try await mover.move(sourceURL: zip1, toDirectory: archivesDir, reason: "Extension .zip") {
            XCTAssertTrue(ExtendedAttributes.isManagedFolder(archivesDir))
        } else {
            XCTFail("Expected new folder creation and move")
        }
        if case .moved = try await mover.move(sourceURL: zip2, toDirectory: archivesDir, reason: "Extension .zip") {
            XCTAssertTrue(FileManager.default.fileExists(atPath: archivesDir.appendingPathComponent("two.zip").path))
        } else {
            XCTFail("Expected second move into Stow-marked folder to succeed without prompt")
        }
    }
}

final class FS04_BundlesSymlinksDotfilesTests: XCTestCase {
    func testBundlesSymlinksDotfilesEmptyAndLockedFilesAreSkipped() throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        // .app and .rtfd directory bundles
        let appBundle = sandbox.downloads.appendingPathComponent("Sample.app")
        let appExec = try sandbox.writeFile(in: appBundle.appendingPathComponent("Contents/MacOS"), name: "Sample", contents: "bin")
        let rtfdBundle = sandbox.downloads.appendingPathComponent("Notes.rtfd")
        _ = try sandbox.writeFile(in: rtfdBundle, name: "TXT.rtf", contents: "rtf")

        // Symlink to external target
        let target = sandbox.root.appendingPathComponent("outside-target.pdf")
        try Data("do-not-touch".utf8).write(to: target)
        let symlink = sandbox.downloads.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        // Dotfiles
        let dsStore = try sandbox.writeFile(name: ".DS_Store", contents: "ds")
        let localized = try sandbox.writeFile(name: ".localized", contents: "loc")
        let envFile = try sandbox.writeFile(name: ".env", contents: "SECRET=1")

        // 0-byte file
        let empty = try sandbox.writeFile(name: "empty.txt", contents: "")

        // uchg immutable locked file
        let locked = try sandbox.writeFile(name: "locked.pdf", contents: "immutable")
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)

        XCTAssertEqual(ScopeFilter.inspectCandidate(appBundle, in: sandbox.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(appExec, in: sandbox.downloads), .failure(.notDirectChild))
        XCTAssertEqual(ScopeFilter.inspectCandidate(rtfdBundle, in: sandbox.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(symlink, in: sandbox.downloads), .failure(.symlink))
        XCTAssertEqual(ScopeFilter.inspectCandidate(dsStore, in: sandbox.downloads), .failure(.hiddenDotfile))
        XCTAssertEqual(ScopeFilter.inspectCandidate(localized, in: sandbox.downloads), .failure(.hiddenDotfile))
        XCTAssertEqual(ScopeFilter.inspectCandidate(envFile, in: sandbox.downloads), .failure(.hiddenDotfile))
        XCTAssertEqual(ScopeFilter.inspectCandidate(empty, in: sandbox.downloads), .failure(.emptyFile))
        XCTAssertEqual(ScopeFilter.inspectCandidate(locked, in: sandbox.downloads), .failure(.lockedFile))

        // Symlink target remains completely untouched.
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "do-not-touch")
    }
}

final class FS05_CollisionsTests: XCTestCase {
    func testExactAndCaseVariantCollisionsPreserveAllFiles() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let docsDir = sandbox.downloads.appendingPathComponent("Documents")
        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)

        let first = try sandbox.writeFile(name: "invoice.pdf", contents: "invoice-1")
        let hash1 = try sandbox.sha256(of: first)
        guard case .moved(let r1) = try await mover.move(sourceURL: first, toDirectory: docsDir, reason: "Extension .pdf") else {
            return XCTFail("First move failed")
        }
        XCTAssertFalse(r1.collided)

        // Same name collision
        let second = try sandbox.writeFile(name: "invoice.pdf", contents: "invoice-2")
        let hash2 = try sandbox.sha256(of: second)
        guard case .moved(let r2) = try await mover.move(sourceURL: second, toDirectory: docsDir, reason: "Extension .pdf") else {
            return XCTFail("Second move failed")
        }
        XCTAssertTrue(r2.collided)
        XCTAssertEqual(r2.destinationURL.lastPathComponent, "invoice (2).pdf")

        // Case-variant collision (triggers on case-insensitive APFS)
        let third = try sandbox.writeFile(name: "INVOICE.PDF", contents: "invoice-3")
        let hash3 = try sandbox.sha256(of: third)
        guard case .moved(let r3) = try await mover.move(sourceURL: third, toDirectory: docsDir, reason: "Extension .pdf") else {
            return XCTFail("Third move failed")
        }
        XCTAssertTrue(r3.collided)
        XCTAssertTrue(["INVOICE (2).PDF", "INVOICE (3).PDF"].contains(r3.destinationURL.lastPathComponent))

        XCTAssertEqual(try sandbox.sha256(of: r1.destinationURL), hash1)
        XCTAssertEqual(try sandbox.sha256(of: r2.destinationURL), hash2)
        XCTAssertEqual(try sandbox.sha256(of: r3.destinationURL), hash3)
    }
}

final class FS07_UndoAndJournalTests: XCTestCase {
    func testRestoreHappyPathCollisionMissingReplacedAndExcluded() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let docsDir = sandbox.downloads.appendingPathComponent("Documents")
        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let recent = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: sandbox.support.appendingPathComponent("recent.json")
        )
        let mover = ExclusiveMover(journal: journal, safetyGate: gate, recentStore: recent)

        // 1. Happy path restore + auto-sort exclusion + hardlink removal
        let original = try sandbox.writeFile(name: "report.pdf", contents: "q4-report")
        guard case .moved(let m1) = try await mover.move(sourceURL: original, toDirectory: docsDir, reason: "Extension .pdf") else {
            return XCTFail("Move failed")
        }
        let recentAfterMove = await recent.entries()
        XCTAssertEqual(recentAfterMove.count, 1)

        let restore1 = try await mover.restore(entryID: m1.entryID)
        XCTAssertEqual(restore1.restoredURL.path, original.path)
        XCTAssertFalse(restore1.collided)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "q4-report")
        let recentAfterRestore = await recent.entries()
        XCTAssertEqual(recentAfterRestore.count, 0)

        // Restored file must be excluded from auto-sorting.
        let gateDecision = await gate.evaluateOnce(url: original, in: sandbox.downloads)
        XCTAssertEqual(gateDecision, .restoredExcluded)

        // 2. Restore with collision at original path
        let second = try sandbox.writeFile(name: "budget.pdf", contents: "budget-original")
        guard case .moved(let m2) = try await mover.move(sourceURL: second, toDirectory: docsDir, reason: "Extension .pdf") else {
            return XCTFail("Move failed")
        }
        let intruder = try sandbox.writeFile(name: "budget.pdf", contents: "new-download")
        let restore2 = try await mover.restore(entryID: m2.entryID)
        XCTAssertTrue(restore2.collided)
        XCTAssertEqual(restore2.restoredURL.lastPathComponent, "budget (restored).pdf")
        XCTAssertEqual(try String(contentsOf: intruder, encoding: .utf8), "new-download")
        XCTAssertEqual(try String(contentsOf: restore2.restoredURL, encoding: .utf8), "budget-original")

        // 3. Restore fails safely if file was modified after move
        let third = try sandbox.writeFile(name: "notes.txt", contents: "v1")
        guard case .moved(let m3) = try await mover.move(sourceURL: third, toDirectory: docsDir, reason: "Extension .txt") else {
            return XCTFail("Move failed")
        }
        try Data("v2-edited".utf8).write(to: m3.destinationURL)
        do {
            _ = try await mover.restore(entryID: m3.entryID)
            XCTFail("Expected fileModifiedOrReplaced error")
        } catch let error as RestoreError {
            guard case .fileModifiedOrReplaced = error else {
                return XCTFail("Unexpected RestoreError: \(error)")
            }
        }

        // 4. Restore fails safely if file was deleted
        try FileManager.default.removeItem(at: m3.destinationURL)
        do {
            _ = try await mover.restore(entryID: m3.entryID)
            XCTFail("Expected destinationMissing error")
        } catch let error as RestoreError {
            guard case .destinationMissing = error else {
                return XCTFail("Unexpected RestoreError: \(error)")
            }
        }
    }

    func testCrashReconciliationAndRetentionPruning() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let docsDir = sandbox.downloads.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        let journal = UndoJournal(
            fileURL: sandbox.support.appendingPathComponent("undo.jsonl"),
            maxRetainedEntries: 2,
            maxRetentionDays: 30
        )

        // Simulate a file moved right before a crash after writing .intent but before .done.
        let movedTarget = try sandbox.writeFile(in: docsDir, name: "crashed.pdf", contents: "pdf-bytes")
        let (fp, _) = try FileFingerprint.inspect(movedTarget)
        let pendingID = try await journal.recordIntent(
            batchID: UUID(),
            sourceURL: sandbox.downloads.appendingPathComponent("crashed.pdf"),
            destinationDirectory: docsDir,
            desiredFileName: "crashed.pdf",
            fingerprint: fp,
            reason: "Extension .pdf"
        )

        let reconciled = try await journal.reconcileUnfinished()
        XCTAssertEqual(reconciled.count, 1)
        XCTAssertEqual(reconciled[0].id, pendingID)
        let loaded = try await journal.entry(id: pendingID)
        XCTAssertEqual(loaded?.status, .completed)
        XCTAssertEqual(loaded?.actualDestinationPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, movedTarget.resolvingSymlinksInPath().path)

        // Add two more entries and prune to maxRetainedEntries = 2.
        for i in 1...2 {
            let id = try await journal.recordIntent(
                batchID: UUID(),
                sourceURL: sandbox.downloads.appendingPathComponent("f\(i).txt"),
                destinationDirectory: docsDir,
                desiredFileName: "f\(i).txt",
                fingerprint: fp,
                reason: "Extension .txt"
            )
            try await journal.recordDone(id: id, actualDestinationURL: docsDir.appendingPathComponent("f\(i).txt"))
        }
        try await journal.prune()
        let remaining = try await journal.entries()
        XCTAssertEqual(remaining.count, 2)
    }
}

final class DirectoryWatcherTests: XCTestCase {
    func testWatcherDetectsTopLevelFilesAndIgnoresNestedSubfolderWrites() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let nestedDir = sandbox.downloads.appendingPathComponent("ExistingFolder")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        final class ObservedCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var names: [String] = []
            private var fulfilled = false

            func record(_ batch: WatchBatch, onTopLevel: () -> Void) {
                lock.lock()
                defer { lock.unlock() }
                for url in batch.changedPaths {
                    names.append(url.lastPathComponent)
                    if url.lastPathComponent == "top-level.txt", !fulfilled {
                        fulfilled = true
                        onTopLevel()
                    }
                }
            }

            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return names
            }
        }

        let expectedTopLevel = expectation(description: "FSEvents sees top-level file")
        let collector = ObservedCollector()

        let watcher = DirectoryWatcher(roots: [sandbox.downloads], latency: 0.05) { batch in
            collector.record(batch) { expectedTopLevel.fulfill() }
        }
        watcher.start()
        defer { watcher.stop() }

        // Allow FSEvents stream to register cleanly.
        try await Task.sleep(for: .milliseconds(200))
        _ = try sandbox.writeFile(in: nestedDir, name: "nested-secret.txt", contents: "nested")
        _ = try sandbox.writeFile(name: "top-level.txt", contents: "top")

        await fulfillment(of: [expectedTopLevel], timeout: 5.0)

        let captured = collector.snapshot()
        XCTAssertTrue(captured.contains("top-level.txt"))
        XCTAssertFalse(captured.contains("nested-secret.txt"))
    }
}

final class RecentDownloadsHardlinkStoreTests: XCTestCase {
    func testHardlinksShareInodeHandleCollisionsAndTrimWithoutTouchingOriginals() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let store = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: sandbox.support.appendingPathComponent("recent-index.json"),
            maxItems: 30
        )

        let invoicesDir = sandbox.downloads.appendingPathComponent("Invoices")
        let workDir = sandbox.downloads.appendingPathComponent("Work")

        // Same-name collision from two different subfolders.
        let fileA = try sandbox.writeFile(in: invoicesDir, name: "report.pdf", contents: "invoice-report")
        let fileB = try sandbox.writeFile(in: workDir, name: "report.pdf", contents: "work-report")

        let baseTime = Date()
        let entryA = try await store.add(originalURL: fileA, addedAt: baseTime)
        let entryB = try await store.add(originalURL: fileB, addedAt: baseTime.addingTimeInterval(1))

        let (origAFP, _) = try FileFingerprint.inspect(fileA)
        let (linkAFP, _) = try FileFingerprint.inspect(URL(fileURLWithPath: entryA.linkPath))
        XCTAssertEqual(origAFP.volumeID, linkAFP.volumeID)
        XCTAssertEqual(origAFP.inode, linkAFP.inode)
        XCTAssertEqual(FileFingerprint.linkCount(of: fileA), 2)
        XCTAssertEqual(URL(fileURLWithPath: entryB.linkPath).lastPathComponent, "report (2).pdf")

        // Add 33 more items (total 35) and verify only newest 30 stay linked while oldest 5 originals survive untouched.
        var extras: [URL] = []
        for idx in 1...33 {
            let f = try sandbox.writeFile(in: workDir, name: "item-\(idx).txt", contents: "payload-\(idx)")
            extras.append(f)
            _ = try await store.add(originalURL: f, addedAt: baseTime.addingTimeInterval(TimeInterval(idx + 1)))
        }

        let entries = await store.entries()
        XCTAssertEqual(entries.count, 30)

        // Oldest items (fileA, fileB, extras[0..2]) were trimmed from Recent, originals stay intact with linkCount == 1.
        XCTAssertFalse(FileManager.default.fileExists(atPath: entryA.linkPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: entryB.linkPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertEqual(FileFingerprint.linkCount(of: fileA), 1)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "invoice-report")
        XCTAssertEqual(FileFingerprint.linkCount(of: extras[2]), 1)
        XCTAssertEqual(FileFingerprint.linkCount(of: extras[32]), 2)
    }
}
