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

// MARK: - S2 Tests (Hardlink Pruning, SL-01, FS-06, D4)

import MDMCore

extension RecentDownloadsHardlinkStoreTests {
    func testReconcilePrunesOrphanedHardlinkWhenSortedOriginalIsDeleted() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let indexURL = sandbox.support.appendingPathComponent("recent-index.json")
        let store = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: indexURL,
            maxItems: 30
        )

        let docsDir = sandbox.downloads.appendingPathComponent("Documents")
        let original = try sandbox.writeFile(in: docsDir, name: "contract.pdf", contents: "important-bytes")
        let entry = try await store.add(originalURL: original)
        XCTAssertEqual(FileFingerprint.linkCount(of: original), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.linkPath))

        // User deletes the sorted original; recent link would otherwise keep bytes alive with st_nlink == 1.
        try FileManager.default.removeItem(at: original)
        XCTAssertEqual(FileFingerprint.linkCount(of: URL(fileURLWithPath: entry.linkPath)), 1)

        let pruned = await store.reconcile()
        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.linkPath))
        let remaining = await store.entries()
        XCTAssertTrue(remaining.isEmpty)

        // Also verify untracked st_nlink == 1 orphan inside recentDirectory is swept on init/reconcile.
        let orphan = try sandbox.writeFile(in: sandbox.recent, name: "stray-orphan.txt", contents: "orphan")
        XCTAssertEqual(FileFingerprint.linkCount(of: orphan), 1)
        let reloaded = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: indexURL,
            maxItems: 30
        )
        let reloadedEntries = await reloaded.entries()
        XCTAssertTrue(reloadedEntries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testReconcileRelinksSafeSaveAndHonorsTrackedDestinationPaths() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let indexURL = sandbox.support.appendingPathComponent("recent-index.json")
        let store = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: indexURL,
            maxItems: 30
        )

        let docsDir = sandbox.downloads.appendingPathComponent("Documents")
        let original = try sandbox.writeFile(in: docsDir, name: "notes.txt", contents: "v1")
        let firstEntry = try await store.add(originalURL: original)

        // Simulate atomic safe-save (replace original with new file -> new inode).
        let tempReplacement = try sandbox.writeFile(in: sandbox.root, name: "notes.tmp", contents: "v2-updated")
        _ = try FileManager.default.replaceItemAt(original, withItemAt: tempReplacement)

        let reconciled = await store.reconcile()
        XCTAssertEqual(reconciled, 1)
        let updatedEntries = await store.entries()
        XCTAssertEqual(updatedEntries.count, 1)
        XCTAssertNotEqual(updatedEntries[0].fingerprint.inode, firstEntry.fingerprint.inode)
        XCTAssertEqual(try String(contentsOfFile: updatedEntries[0].linkPath, encoding: .utf8), "v2-updated")

        // If trackedDestinationPaths no longer includes `original`, prune the recent link without deleting `original`.
        let dropped = await store.reconcile(trackedDestinationPaths: [])
        XCTAssertEqual(dropped, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: updatedEntries[0].linkPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }
}

final class SL01_Layer1ClassifierTests: XCTestCase {
    func testLayer1PrecedenceAndReadableReasonsOffline() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let config = Layer1Configuration(
            userRules: [
                ClassificationRule(
                    name: "Q4 Tax PDFs",
                    destinationFolder: "Taxes-2026",
                    tag: "q4-tax",
                    fileExtension: "pdf"
                ),
            ],
            domainFolders: Layer1Configuration.defaultDomainFolders,
            tagFolders: ["research": "Papers"],
            sourceAppFolders: ["Figma": "Design"],
            filenamePatterns: Layer1Configuration.defaultFilenamePatterns,
            extensionFolders: Layer1Configuration.defaultExtensionFolders
        )

        // 1. User rule beats domain, tag, filename, and extension.
        let taxPDF = try sandbox.writeFile(name: "invoice-q4.pdf", contents: "pdf")
        let ruleMatch = Layer1Classifier.classify(
            fileURL: taxPDF,
            metadata: SourceMetadata(
                sourceApp: "Chrome",
                sourceURLs: ["https://arxiv.org/pdf/1234.pdf"],
                tag: "q4-tax"
            ),
            configuration: config
        )
        XCTAssertEqual(ruleMatch?.destinationFolder, "Taxes-2026")
        XCTAssertEqual(ruleMatch?.reason, "Rule: Q4 Tax PDFs")

        // 2. Source domain (via kMDItemWhereFroms) beats filename pattern & extension.
        let arxivPDF = try sandbox.writeFile(name: "receipt-paper.pdf", contents: "pdf")
        try ExtendedAttributes.set(
            ExtendedAttributes.whereFromsKey,
            data: try PropertyListSerialization.data(
                fromPropertyList: ["https://arxiv.org/pdf/2501.0001.pdf"],
                format: .binary,
                options: 0
            ),
            at: arxivPDF
        )
        let domainMatch = Layer1Classifier.classify(fileURL: arxivPDF, metadata: nil, configuration: config)
        XCTAssertEqual(domainMatch?.destinationFolder, "Research")
        XCTAssertEqual(domainMatch?.reason, "Domain: arxiv.org")

        // 3. Tag / Source App beats filename pattern & extension.
        let taggedCSV = try sandbox.writeFile(name: "invoice.csv", contents: "a,b")
        let tagMatch = Layer1Classifier.classify(
            fileURL: taggedCSV,
            metadata: SourceMetadata(sourceApp: "Terminal", tag: "research"),
            configuration: config
        )
        XCTAssertEqual(tagMatch?.destinationFolder, "Papers")
        XCTAssertEqual(tagMatch?.reason, "Tag: research")

        let figmaZip = try sandbox.writeFile(name: "export.zip", contents: "zip")
        let appMatch = Layer1Classifier.classify(
            fileURL: figmaZip,
            metadata: SourceMetadata(sourceApp: "Figma"),
            configuration: config
        )
        XCTAssertEqual(appMatch?.destinationFolder, "Design")
        XCTAssertEqual(appMatch?.reason, "App: Figma")

        // 4. Filename pattern beats generic extension.
        let invoicePDF = try sandbox.writeFile(name: "acme-invoice-nov.pdf", contents: "pdf")
        let patternMatch = Layer1Classifier.classify(fileURL: invoicePDF, metadata: nil, configuration: config)
        XCTAssertEqual(patternMatch?.destinationFolder, "Invoices")
        XCTAssertEqual(patternMatch?.reason, "Pattern: Invoice/Receipt")

        // 5. Extension seeded from MDMCore.Category.
        let archive = try sandbox.writeFile(name: "bundle.7z", contents: "7z")
        let extMatch = Layer1Classifier.classify(fileURL: archive, metadata: nil, configuration: config)
        XCTAssertEqual(extMatch?.destinationFolder, "Archives")
        XCTAssertEqual(extMatch?.reason, "Extension .7z")
        XCTAssertEqual(extMatch?.isGenericExtensionOnly, true)

        // 6. Unknown extension returns nil (leaves file in place).
        let unknown = try sandbox.writeFile(name: "weights.custombin", contents: "bin")
        XCTAssertNil(Layer1Classifier.classify(fileURL: unknown, metadata: nil, configuration: config))
    }

    func testSourceMetadataStoreNeverGuessesTerminalWithoutMetadataOrOpenFD() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let store = SourceMetadataStore(storageURL: sandbox.support.appendingPathComponent("source-meta.json"))
        let plainFile = try sandbox.writeFile(name: "script-output.csv", contents: "x,y")

        let noMeta = await store.captureFromDisk(url: plainFile, openPIDs: [])
        XCTAssertNil(noMeta.sourceApp)
        XCTAssertNil(noMeta.tag)

        // Quarantine attribute normalizes "Google Chrome" -> "Chrome".
        let chromeFile = try sandbox.writeFile(name: "report.pdf", contents: "pdf")
        try ExtendedAttributes.set(
            ExtendedAttributes.quarantineKey,
            data: Data("0081;65f00000;Google Chrome;UUID-1".utf8),
            at: chromeFile
        )
        let chromeMeta = await store.captureFromDisk(url: chromeFile)
        XCTAssertEqual(chromeMeta.sourceApp, "Chrome")
    }
}

final class FS06_SweepPlanTests: XCTestCase {
    func testPreviewMatchesApplyWithExclusionsAndExistingSubfoldersUntouched() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0.05,
            stabilitySamples: 2
        ))
        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        let recent = RecentDownloadsHardlinkStore(
            recentDirectory: sandbox.recent,
            indexFileURL: sandbox.support.appendingPathComponent("recent.json")
        )
        let mover = ExclusiveMover(journal: journal, safetyGate: gate, recentStore: recent)
        let metadataStore = SourceMetadataStore(storageURL: sandbox.support.appendingPathComponent("meta.json"))
        let planner = SweepPlanner(
            safetyGate: gate,
            mover: mover,
            metadataStore: metadataStore,
            policyStateURL: sandbox.support.appendingPathComponent("policy.json")
        )

        // 2 pre-existing user subfolders with nested files (must remain 100% untouched).
        let taxesFolder = sandbox.downloads.appendingPathComponent("Taxes-2025")
        let nestedKeep = try sandbox.writeFile(in: taxesFolder, name: "w2.pdf", contents: "keep-w2")
        let emptyUserFolder = sandbox.downloads.appendingPathComponent("EmptyUserFolder")
        try FileManager.default.createDirectory(at: emptyUserFolder, withIntermediateDirectories: true)

        // 25 mixed top-level files: 20 matched + 5 unknown extension (or 25 matched and 3 unchecked).
        // Per FS-06: create 25 sortable mixed files + 2 existing subfolders, uncheck 3, sweep 22!
        var createdFiles: [URL] = []
        let extensions = ["pdf", "png", "dmg", "zip", "txt"]
        for idx in 1...25 {
            let ext = extensions[(idx - 1) % extensions.count]
            let file = try sandbox.writeFile(name: "file-\(idx).\(ext)", contents: "payload-\(idx)")
            createdFiles.append(file)
        }
        // Plus an unknown extension file that should remain untouched.
        let unknownFile = try sandbox.writeFile(name: "mystery.xyzunknown", contents: "unknown")

        // Before first Preview Sweep, D4 auto-sort is disabled.
        let eligibleBefore = await planner.isAutoSortEligible(for: createdFiles[0])
        XCTAssertFalse(eligibleBefore)

        // Dry-run preview must create zero destination folders and move zero files.
        var plan = await planner.preview(in: sandbox.downloads)
        XCTAssertEqual(plan.items.count, 25)
        XCTAssertTrue(plan.skipped.contains { $0.sourceURL.lastPathComponent == "mystery.xyzunknown" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Documents").path))
        for file in createdFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }

        // Uncheck 3 items from the plan.
        let excludedIDs = Set(plan.items.prefix(3).map(\.id))
        let excludedNames = Set(plan.items.prefix(3).map { $0.sourceURL.lastPathComponent })
        plan.exclude(ids: excludedIDs)

        let result = await planner.apply(plan)
        XCTAssertEqual(result.moved.count, 22)
        XCTAssertEqual(result.skippedExcluded.count, 3)
        XCTAssertTrue(result.failures.isEmpty)

        // Verify 100% parity between dry-run plan and moved items / UndoJournal.
        let journalEntries = try await journal.entries()
        XCTAssertEqual(journalEntries.count, 22)
        for item in plan.items where !excludedIDs.contains(item.id) {
            let matchingMove = result.moved.first { $0.sourceURL.path == item.sourceURL.path }
            XCTAssertNotNil(matchingMove)
            XCTAssertEqual(matchingMove?.destinationURL.deletingLastPathComponent().path, item.destinationDirectory.path)
            XCTAssertEqual(matchingMove?.fingerprint, item.fingerprint)
            let jEntry = journalEntries.first { $0.id == matchingMove?.entryID }
            XCTAssertEqual(jEntry?.reason, item.reason)
        }

        // Verify the 3 unchecked items, unknown file, and 2 subfolders stayed untouched.
        for name in excludedNames {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent(name).path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknownFile.path))
        XCTAssertEqual(try String(contentsOf: nestedKeep, encoding: .utf8), "keep-w2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: emptyUserFolder.path))

        // D4: after first Preview Sweep, remaining baseline files are still NOT auto-sorted,
        // while brand-new arrivals ARE auto-sort eligible!
        let remainingExcluded = sandbox.downloads.appendingPathComponent(excludedNames.first!)
        let isBaselineEligible = await planner.isAutoSortEligible(for: remainingExcluded)
        XCTAssertFalse(isBaselineEligible)
        let brandNew = try sandbox.writeFile(name: "fresh-arrival.pdf", contents: "new-pdf")
        let isNewEligible = await planner.isAutoSortEligible(for: brandNew)
        XCTAssertTrue(isNewEligible)
        let autoPlan = await planner.planAutoSortItem(at: brandNew, in: sandbox.downloads)
        XCTAssertEqual(autoPlan?.items.count, 1)
        let autoResult = await planner.apply(autoPlan!)
        XCTAssertEqual(autoResult.moved.count, 1)
    }

    func testApplySkipsModifiedFileAndEnforcesExistingFolderApproval() async throws {
        let sandbox = try TempSandbox()
        defer { sandbox.cleanup() }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let metadataStore = SourceMetadataStore()
        let planner = SweepPlanner(safetyGate: gate, mover: mover, metadataStore: metadataStore)

        // Pre-existing user folder named "Documents" without Stow's xattr mark.
        let existingDocs = sandbox.downloads.appendingPathComponent("Documents")
        let keepDoc = try sandbox.writeFile(in: existingDocs, name: "existing.pdf", contents: "keep-me")

        let pdf1 = try sandbox.writeFile(name: "new-1.pdf", contents: "one")
        let pdf2 = try sandbox.writeFile(name: "new-2.pdf", contents: "two")

        let plan = await planner.preview(in: sandbox.downloads)
        XCTAssertEqual(plan.unapprovedExistingFolders.map(\.path), [existingDocs.path])
        XCTAssertTrue(plan.items.allSatisfy(\.requiresFolderApproval))

        // Modify pdf2 on disk after preview -> apply must skip it as changed even when folder is approved.
        try Data("two-mutated".utf8).write(to: pdf2)

        // First apply without approval: moves nothing into unapproved folder.
        let unapprovedResult = await planner.apply(plan)
        XCTAssertTrue(unapprovedResult.moved.isEmpty)
        XCTAssertEqual(unapprovedResult.skippedAwaitingFolderApproval.count, 1)
        XCTAssertEqual(unapprovedResult.skippedGateOrChanged.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdf1.path))

        // Now approve "Documents" folder and re-apply: pdf1 moves, pdf2 still skipped as changed, existing.pdf untouched.
        let approvedResult = await planner.apply(plan, approvedExistingFolders: [existingDocs])
        XCTAssertEqual(approvedResult.moved.count, 1)
        XCTAssertEqual(approvedResult.moved[0].sourceURL.lastPathComponent, "new-1.pdf")
        XCTAssertEqual(approvedResult.skippedGateOrChanged.count, 1)
        XCTAssertEqual(try String(contentsOf: keepDoc, encoding: .utf8), "keep-me")
    }
}
