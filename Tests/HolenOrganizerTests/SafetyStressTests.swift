import Foundation
import XCTest
@testable import HolenOrganizer

final class SafetyStressTests: XCTestCase {
    func testRestoreRejectsRecreatedRootAfterRestart() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let fm = FileManager.default
        let url = box.support.appendingPathComponent("undo.jsonl")
        let mover = ExclusiveMover(journal: UndoJournal(fileURL: url))
        let file = box.downloads.appendingPathComponent("sample.txt")
        let folder = box.downloads.appendingPathComponent("Documents")
        try Data("keep".utf8).write(to: file)
        guard case .moved(let move) = try await mover.move(sourceURL: file, toDirectory: folder, reason: "test") else {
            return XCTFail("Move failed")
        }
        let old = box.root.appendingPathComponent("former")
        try fm.moveItem(at: box.downloads, to: old)
        try fm.createDirectory(at: box.downloads, withIntermediateDirectories: false)
        try fm.moveItem(at: old.appendingPathComponent("Documents"), to: folder)
        let restarted = ExclusiveMover(journal: UndoJournal(fileURL: url))
        do {
            _ = try await restarted.restore(entryID: move.entryID)
            XCTFail("Restored into replacement root")
        } catch RestoreError.renameFailed { }
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: move.destinationURL), Data("keep".utf8))
    }

    func testForeignParentAndCopiedMarkerCannotGrantAccess() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let fm = FileManager.default
        let source = box.downloads.appendingPathComponent("private.pdf")
        try Data("retain".utf8).write(to: source)
        let mover = ExclusiveMover(journal: UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl")))
        let link = box.downloads.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: link, withDestinationURL: box.support)
        for parent in [link, box.support] {
            do {
                _ = try await mover.move(sourceURL: source, toDirectory: parent.appendingPathComponent("External"), reason: "test")
                XCTFail("Foreign parent accepted")
            } catch MoverError.destinationNotDirectory { }
        }
        XCTAssertFalse(fm.fileExists(atPath: box.support.appendingPathComponent("External").path))
        let dest = box.downloads.appendingPathComponent("Documents")
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try ExtendedAttributes.markManagedFolder(dest)
        let identity = try XCTUnwrap(ExclusiveMover.folderIdentity(dest))
        try fm.moveItem(at: dest, to: box.downloads.appendingPathComponent("old"))
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try ExtendedAttributes.markManagedFolder(dest)
        await mover.approvePreviewFolder(dest, identity: identity)
        guard case .requiresFolderApproval = try await mover.move(sourceURL: source, toDirectory: dest, reason: "test") else {
            return XCTFail("Copied marker or stale preview granted approval")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("retain".utf8))
    }

    func testTornAppendBackedUpBeforeReconciliation() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let url = box.support.appendingPathComponent("undo.jsonl")
        let journal = UndoJournal(fileURL: url)
        let source = box.downloads.appendingPathComponent("original.txt")
        try Data("keep".utf8).write(to: source)
        let id = try await journal.recordIntent(batchID: UUID(), sourceURL: source, destinationDirectory: box.downloads.appendingPathComponent("Documents"), desiredFileName: "original.txt", fingerprint: FileFingerprint.inspect(source).fingerprint, reason: "test")
        let damaged = try Data(contentsOf: url) + Data([123,34,0xe2])
        try damaged.write(to: url)
        _ = try await journal.reconcileUnfinished()
        let entry = try await journal.entry(id: id)
        XCTAssertEqual(entry?.status, .failed)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: box.support, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains("backup-") })
        XCTAssertEqual(try Data(contentsOf: backup), damaged)
        XCTAssertEqual(try Data(contentsOf: source), Data("keep".utf8))
    }

    func testInterruptedMoveWithUnknownOriginalStopsRecovery() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        let displaced = box.root.appendingPathComponent("displaced.pdf")
        let destination = box.downloads.appendingPathComponent("Documents")
        try Data("original".utf8).write(to: source)
        let fingerprint = try FileFingerprint.inspect(source).fingerprint
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let id = try await journal.recordIntent(batchID: UUID(), sourceURL: source, destinationDirectory: destination, desiredFileName: "report.pdf", fingerprint: fingerprint, reason: "test")
        try FileManager.default.moveItem(at: source, to: displaced)
        try Data("replacement".utf8).write(to: source)
        do {
            _ = try await journal.reconcileUnfinished()
            XCTFail("Recovery must stop when the original cannot be located")
        } catch UndoJournalError.recoveryRequired { }
        let entry = try await journal.entry(id: id)
        XCTAssertEqual(entry?.status, .pending)
        XCTAssertEqual(try String(contentsOf: displaced, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "replacement")
    }

    func testDestinationReplacementAfterRenamePreservesBothFiles() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        let destination = box.downloads.appendingPathComponent("Documents")
        let movedDirectory = box.downloads.appendingPathComponent("Documents-original")
        let outside = box.root.appendingPathComponent("outside")
        try Data("original".utf8).write(to: source)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        await mover.setAfterMoveRenameForTesting { old, moved in
            try? FileManager.default.moveItem(at: moved.deletingLastPathComponent(), to: movedDirectory)
            try? FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
            try? Data("replacement".utf8).write(to: old)
        }
        do {
            _ = try await mover.move(sourceURL: source, toDirectory: destination, reason: "test")
            XCTFail("A replaced destination must not be reported as a successful move")
        } catch MoverError.destinationChanged { }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "replacement")
        XCTAssertEqual(try String(contentsOf: movedDirectory.appendingPathComponent("report.pdf"), encoding: .utf8), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("report.pdf").path))
        let entries = try await journal.entries()
        XCTAssertEqual(entries.first?.status, .failed)
    }

    func testRestoreRefusesWhenOriginalFolderIsSwappedForSymlink() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        let destination = box.downloads.appendingPathComponent("Documents")
        let outside = box.root.appendingPathComponent("outside")
        let displaced = box.root.appendingPathComponent("downloads-displaced")
        try Data("contents".utf8).write(to: source)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        guard case .moved(let moved) = try await mover.move(sourceURL: source, toDirectory: destination, reason: "test") else {
            return XCTFail("expected move")
        }
        do {
            _ = try await mover.restore(entryID: moved.entryID) { parent in
                try? FileManager.default.moveItem(at: parent, to: displaced)
                try? FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
            }
            XCTFail("Restore must stop when the original folder was replaced")
        } catch let error as RestoreError {
            guard case .renameFailed = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: displaced.appendingPathComponent("Documents/report.pdf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("report.pdf").path))
    }

    func testDestinationReplacementCannotRedirectMoveOutsideRoot() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        let destination = box.downloads.appendingPathComponent("Documents")
        let movedDirectory = box.downloads.appendingPathComponent("Documents-original")
        let outside = box.root.appendingPathComponent("outside")
        try Data("file contents".utf8).write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        let approved = await mover.approveExistingFolder(destination)
        XCTAssertTrue(approved)
        await mover.setBeforeMoveRenameForTesting { path in
            try? FileManager.default.moveItem(at: path, to: movedDirectory)
            try? FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
        }
        do {
            _ = try await mover.move(sourceURL: source, toDirectory: destination, reason: "test")
            XCTFail("A replaced destination must not be used")
        } catch { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("report.pdf").path))
    }

    func testMoverRejectsFileChangedAfterSafetyCheck() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        try Data("initial".utf8).write(to: source)
        let expected = try FileFingerprint.inspect(source).fingerprint
        try Data("changed after safety check".utf8).write(to: source)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        do {
            _ = try await mover.move(sourceURL: source, toDirectory: box.downloads.appendingPathComponent("Documents"), reason: "test", expectedFingerprint: expected)
            XCTFail("The changed file must remain in place")
        } catch MoverError.sourceChanged { }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "changed after safety check")
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.downloads.appendingPathComponent("Documents").path))
    }

    func testWriterChangesFileImmediatelyAfterRename() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        try Data("initial".utf8).write(to: source)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        await mover.setAfterMoveRenameForTesting { _, destination in
            try? Data("updated by writer".utf8).write(to: destination)
        }
        do {
            _ = try await mover.move(sourceURL: source, toDirectory: box.downloads.appendingPathComponent("Documents"), reason: "test")
            XCTFail("A changed file must not be reported as a successful move")
        } catch MoverError.sourceChanged { }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "updated by writer")
        let entries = try await journal.entries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.status, .failed)
    }

    func testWriterChangesFileAndOldPathIsReoccupied() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }
        let source = box.downloads.appendingPathComponent("report.pdf")
        let destination = box.downloads.appendingPathComponent("Documents/report.pdf")
        try Data("initial".utf8).write(to: source)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        await mover.setAfterMoveRenameForTesting { old, moved in
            try? Data("updated by writer".utf8).write(to: moved)
            try? Data("new file at old path".utf8).write(to: old)
        }
        do {
            _ = try await mover.move(sourceURL: source, toDirectory: destination.deletingLastPathComponent(), reason: "test")
            XCTFail("A changed file must not be reported as a successful move")
        } catch MoverError.sourceChanged { }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "new file at old path")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "updated by writer")
        let entries = try await journal.entries()
        XCTAssertEqual(entries.first?.status, .failed)
    }

    func testFolderAppearingBeforePublishRequiresApproval() async throws {
        let box = try makeSandbox(); defer { box.cleanup() }
        let file = box.downloads.appendingPathComponent("race.pdf")
        let folder = box.downloads.appendingPathComponent("Documents")
        try Data("keep".utf8).write(to: file)
        let mover = ExclusiveMover(journal: UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl")))
        await mover.setBeforeFolderPublishForTesting { path in
            try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        guard case .requiresFolderApproval = try await mover.move(sourceURL: file, toDirectory: folder, reason: "test") else { return XCTFail("Approval bypassed") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("race.pdf").path))
    }

    func testExplicitResolveForMissingPendingMove() async throws {
        let box = try makeSandbox(); defer { box.cleanup() }
        let file = box.downloads.appendingPathComponent("missing.pdf")
        let folder = box.downloads.appendingPathComponent("Documents")
        try Data("keep".utf8).write(to: file)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let id = try await journal.recordIntent(batchID: UUID(), sourceURL: file, destinationDirectory: folder, desiredFileName: file.lastPathComponent, fingerprint: FileFingerprint.inspect(file).fingerprint, reason: "test")
        try FileManager.default.removeItem(at: file)
        do { _ = try await journal.reconcileUnfinished(); XCTFail("Must require review") } catch UndoJournalError.recoveryRequired { }
        let issues = try await journal.recoveryIssues()
        let issue = try XCTUnwrap(issues.first)
        XCTAssertEqual(issue.sourcePath, file.path)
        XCTAssertEqual(issue.destinationPath, folder.appendingPathComponent(file.lastPathComponent).path)
        try await journal.resolveRecovery(issue)
        let entry = try await journal.entry(id: id)
        XCTAssertEqual(entry?.status, .failed)
        XCTAssertTrue(entry?.errorMessage?.contains("User resolved") == true)
        _ = try await journal.reconcileUnfinished()
    }

    func testRestoreThroughSymlinkedRoot() async throws {
        let box = try makeSandbox(); defer { box.cleanup() }
        let link = box.root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: box.downloads)
        let file = link.appendingPathComponent("sample.pdf")
        try Data("keep".utf8).write(to: file)
        let mover = ExclusiveMover(journal: UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl")))
        guard case .moved(let move) = try await mover.move(sourceURL: file, toDirectory: link.appendingPathComponent("Documents"), reason: "test") else { return XCTFail("Move failed") }
        _ = try await mover.restore(entryID: move.entryID)
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
    }

    func testTruncatedFirstJournalRecordCanBeRecovered() async throws {
        let box = try makeSandbox(); defer { box.cleanup() }
        let url = box.support.appendingPathComponent("undo.jsonl")
        try Data("{\"kind\":".utf8).write(to: url)
        let journal = UndoJournal(fileURL: url)
        let entries = try await journal.reconcileUnfinished()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertTrue(try Data(contentsOf: url).isEmpty)
    }

    func testMissingInterruptedRestoreRequiresExplicitResolve() async throws {
        let box = try makeSandbox(); defer { box.cleanup() }
        let file = box.downloads.appendingPathComponent("restore.pdf")
        let folder = box.downloads.appendingPathComponent("Documents")
        try Data("keep".utf8).write(to: file)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal)
        guard case .moved(let move) = try await mover.move(sourceURL: file, toDirectory: folder, reason: "test") else { return XCTFail("Move failed") }
        try await journal.beginRestore(id: move.entryID, from: move.destinationURL, to: file, fingerprint: move.fingerprint)
        try FileManager.default.removeItem(at: move.destinationURL)
        do { _ = try await journal.reconcileUnfinished(); XCTFail("Must require review") } catch UndoJournalError.recoveryRequired { }
        let issues = try await journal.recoveryIssues()
        let issue = try XCTUnwrap(issues.first)
        XCTAssertTrue(issue.isRestore)
        XCTAssertEqual(issue.sourcePath, move.destinationURL.path)
        XCTAssertEqual(issue.destinationPath, file.path)
        try await journal.resolveRecovery(issue)
        let pending = await journal.hasPendingRestore()
        XCTAssertFalse(pending)
        let entry = try await journal.entry(id: move.entryID)
        XCTAssertEqual(entry?.status, .failed)
        _ = try await journal.reconcileUnfinished()
    }

    private func makeSandbox() throws -> (root: URL, downloads: URL, desktop: URL, support: URL, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenSafetyStress-\(UUID().uuidString)", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return (root, downloads, desktop, support, { try? FileManager.default.removeItem(at: root) })
    }

    func testFlatInstallersSortWhileBundlePkgXcodeprojAndFinderAliasAreSkipped() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let flatDMG = box.downloads.appendingPathComponent("Installer.dmg")
        let flatPKG = box.downloads.appendingPathComponent("Tool.pkg")
        try Data("dmg-bytes".utf8).write(to: flatDMG)
        try Data("pkg-bytes".utf8).write(to: flatPKG)

        let bundlePKG = box.downloads.appendingPathComponent("BundleInstaller.pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: bundlePKG.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("info".utf8).write(to: bundlePKG.appendingPathComponent("Contents/Info.plist"))

        let xcodeproj = box.downloads.appendingPathComponent("Sample.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: xcodeproj, withIntermediateDirectories: true)
        try Data("// pbxproj".utf8).write(to: xcodeproj.appendingPathComponent("project.pbxproj"))

        let aliasTarget = box.root.appendingPathComponent("outside-secret.pdf")
        try Data("keep-me-outside".utf8).write(to: aliasTarget)
        let aliasURL = box.downloads.appendingPathComponent("SecretAlias.pdf")
        let bookmark = try aliasTarget.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: aliasURL)

        if case .success = ScopeFilter.inspectCandidate(flatDMG, in: box.downloads) {} else {
            XCTFail("Expected flat .dmg to be eligible")
        }
        if case .success = ScopeFilter.inspectCandidate(flatPKG, in: box.downloads) {} else {
            XCTFail("Expected flat .pkg to be eligible")
        }
        XCTAssertEqual(ScopeFilter.inspectCandidate(bundlePKG, in: box.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(xcodeproj, in: box.downloads), .failure(.directoryOrBundle))
        XCTAssertEqual(ScopeFilter.inspectCandidate(aliasURL, in: box.downloads), .failure(.finderAlias))

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let metadata = SourceMetadataStore(storageURL: box.support.appendingPathComponent("metadata.json"))
        let planner = SweepPlanner(safetyGate: gate, mover: mover, metadataStore: metadata)

        let plan = await planner.preview(in: box.downloads, waitForStability: false)
        XCTAssertEqual(Set(plan.items.map(\.sourceURL.lastPathComponent)), ["Installer.dmg", "Tool.pkg"])
        XCTAssertEqual(Set(plan.items.map(\.destinationFolderName)), ["Installers"])

        let result = await planner.apply(plan)
        XCTAssertEqual(result.moved.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.downloads.appendingPathComponent("Installers/Installer.dmg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.downloads.appendingPathComponent("Installers/Tool.pkg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundlePKG.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: xcodeproj.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliasURL.path))
        XCTAssertEqual(try String(contentsOf: aliasTarget, encoding: .utf8), "keep-me-outside")
    }

    func testMultiRootApprovalKeepsSeparateBaselinesProtected() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let dlOld = box.downloads.appendingPathComponent("old-dl.pdf")
        let dlPick = box.downloads.appendingPathComponent("pick-dl.pdf")
        let deskOld = box.desktop.appendingPathComponent("old-desk.png")
        let deskPick = box.desktop.appendingPathComponent("pick-desk.png")
        try Data("1".utf8).write(to: dlOld)
        try Data("2".utf8).write(to: dlPick)
        try Data("3".utf8).write(to: deskOld)
        try Data("4".utf8).write(to: deskPick)

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let metadata = SourceMetadataStore(storageURL: box.support.appendingPathComponent("metadata.json"))
        let policyURL = box.support.appendingPathComponent("sort-policy.json")
        let planner = SweepPlanner(safetyGate: gate, mover: mover, metadataStore: metadata, policyStateURL: policyURL)

        var dlPlan = await planner.preview(in: box.downloads, waitForStability: false)
        if let idx = dlPlan.items.firstIndex(where: { $0.sourceURL.lastPathComponent == "old-dl.pdf" }) {
            dlPlan.items[idx].isIncluded = false
        }
        _ = await planner.apply(dlPlan)

        var deskPlan = await planner.preview(in: box.desktop, waitForStability: false)
        if let idx = deskPlan.items.firstIndex(where: { $0.sourceURL.lastPathComponent == "old-desk.png" }) {
            deskPlan.items[idx].isIncluded = false
        }
        _ = await planner.apply(deskPlan)

        let dlNew = box.downloads.appendingPathComponent("new-dl.pdf")
        let deskNew = box.desktop.appendingPathComponent("new-desk.png")
        try Data("5".utf8).write(to: dlNew)
        try Data("6".utf8).write(to: deskNew)

        _ = await planner.autoSortNewFiles(in: box.downloads)
        _ = await planner.autoSortNewFiles(in: box.desktop)

        // Baseline excluded files in BOTH roots must remain untouched; new arrivals in BOTH roots sort.
        XCTAssertTrue(FileManager.default.fileExists(atPath: dlOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: deskOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.downloads.appendingPathComponent("Documents/new-dl.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.desktop.appendingPathComponent("Images/new-desk.png").path))
    }

    func testHighVolumeConcurrentMutationsRestoreAndRestartIntegrity() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let trash = box.root.appendingPathComponent("TestTrash", isDirectory: true)
        let recent = RecentDownloadsHardlinkStore(
            recentDirectory: box.support.appendingPathComponent("Recent Downloads"),
            indexFileURL: box.support.appendingPathComponent("recent-index.json"),
            maxItems: 30,
            retireItem: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            }
        )

        // Pre-existing user subfolder must remain completely untouched.
        let userSubfolder = box.downloads.appendingPathComponent("UserTaxes", isDirectory: true)
        try FileManager.default.createDirectory(at: userSubfolder, withIntermediateDirectories: true)
        let nestedFile = userSubfolder.appendingPathComponent("2025-return.pdf")
        try Data("tax-secret".utf8).write(to: nestedFile)

        // Active partial download + hidden dotfile must remain untouched.
        let partial = box.downloads.appendingPathComponent("movie.mp4.crdownload")
        let dotfile = box.downloads.appendingPathComponent(".DS_Store")
        try Data("partial".utf8).write(to: partial)
        try Data("ds".utf8).write(to: dotfile)

        // Create 80 mixed regular files across Extensions.
        let extensions = ["pdf", "png", "zip", "dmg"]
        for idx in 0..<80 {
            let ext = extensions[idx % extensions.count]
            let url = box.downloads.appendingPathComponent("batch-\(idx).\(ext)")
            try Data("payload-\(idx)".utf8).write(to: url)
        }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let journalURL = box.support.appendingPathComponent("undo.jsonl")
        let policyURL = box.support.appendingPathComponent("sort-policy.json")
        let journal = UndoJournal(fileURL: journalURL)
        let mover = ExclusiveMover(journal: journal, safetyGate: gate, recentStore: recent)
        let metadata = SourceMetadataStore(storageURL: box.support.appendingPathComponent("metadata.json"))
        let planner = SweepPlanner(safetyGate: gate, mover: mover, metadataStore: metadata, policyStateURL: policyURL)

        let plan = await planner.preview(in: box.downloads, waitForStability: false)
        XCTAssertEqual(plan.items.count, 80)

        // Mutate 3 files AFTER preview and BEFORE apply; delete 1 file; leave 76 untouched.
        for idx in [5, 25, 55] {
            let ext = extensions[idx % extensions.count]
            let mutated = box.downloads.appendingPathComponent("batch-\(idx).\(ext)")
            try Data("mutated-after-preview-\(idx)".utf8).write(to: mutated)
        }
        try FileManager.default.removeItem(at: box.downloads.appendingPathComponent("batch-70.\(extensions[70 % extensions.count])"))

        let applyResult = await planner.apply(plan)
        XCTAssertEqual(applyResult.moved.count, 76)
        XCTAssertEqual(applyResult.skippedGateOrChanged.count, 4)
        XCTAssertEqual(applyResult.failures.count, 0)

        // Recent Downloads must respect the 30-item cap and share APFS inodes with originals.
        let recentEntries = await recent.entries()
        XCTAssertLessThanOrEqual(recentEntries.count, 30)
        for entry in recentEntries {
            let origFP = try FileFingerprint.inspect(URL(fileURLWithPath: entry.originalPath)).fingerprint
            let linkFP = try FileFingerprint.inspect(URL(fileURLWithPath: entry.linkPath)).fingerprint
            XCTAssertEqual(origFP.inode, linkFP.inode)
        }

        // Delete 5 sorted originals directly from destination folders, then reconcile recent links.
        for move in applyResult.moved.prefix(5) {
            try FileManager.default.removeItem(at: move.destinationURL)
        }
        let pruned = await recent.reconcile()
        XCTAssertGreaterThanOrEqual(pruned, 0)

        // Restore 10 moved files via ExclusiveMover.
        var restoredNames: [String] = []
        for move in applyResult.moved.suffix(10) {
            let restored = try await mover.restore(entryID: move.entryID)
            restoredNames.append(restored.restoredURL.lastPathComponent)
        }

        // Simulate app restart with fresh instances reading from disk.
        let journal2 = UndoJournal(fileURL: journalURL)
        let recent2 = RecentDownloadsHardlinkStore(
            recentDirectory: box.support.appendingPathComponent("Recent Downloads"),
            indexFileURL: box.support.appendingPathComponent("recent-index.json"),
            maxItems: 30,
            retireItem: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            }
        )
        let gate2 = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let mover2 = ExclusiveMover(journal: journal2, safetyGate: gate2, recentStore: recent2)
        let planner2 = SweepPlanner(safetyGate: gate2, mover: mover2, metadataStore: metadata, policyStateURL: policyURL)

        _ = try await journal2.reconcileUnfinished()
        _ = await planner2.autoSortNewFiles(in: box.downloads)

        // Restored files and mutated baseline files must remain in Downloads root after restart.
        for name in restoredNames {
            XCTAssertTrue(FileManager.default.fileExists(atPath: box.downloads.appendingPathComponent(name).path), "\(name) must stay excluded after restart")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dotfile.path))
        XCTAssertEqual(try String(contentsOf: nestedFile, encoding: .utf8), "tax-secret")

        let allEntries = try await journal2.entries()
        XCTAssertEqual(allEntries.count, 76)
    }

    func testLegacyJournalEntryWithoutOriginalFolderFailsClosedOnRestore() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let docs = box.downloads.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let movedFile = docs.appendingPathComponent("legacy.pdf")
        try Data("legacy-data".utf8).write(to: movedFile)
        let (fp, _) = try FileFingerprint.inspect(movedFile)

        let id = UUID()
        let batchID = UUID()
        let source = box.downloads.appendingPathComponent("legacy.pdf")
        let fpJSON = String(decoding: try JSONEncoder().encode(fp), as: UTF8.self)
        let ts = "2026-12-01T10:00:00Z"
        let lines = [
            "{\"batchID\":\"\(batchID.uuidString)\",\"desiredFileName\":\"legacy.pdf\",\"fingerprint\":\(fpJSON),\"id\":\"\(id.uuidString)\",\"kind\":\"intent\",\"plannedDestinationDirectory\":\"\(docs.path)\",\"reason\":\"Legacy test\",\"sourcePath\":\"\(source.path)\",\"timestamp\":\"\(ts)\"}",
            "{\"actualDestinationPath\":\"\(movedFile.path)\",\"id\":\"\(id.uuidString)\",\"kind\":\"done\",\"timestamp\":\"\(ts)\"}"
        ].joined(separator: "\n") + "\n"

        let journalURL = box.support.appendingPathComponent("undo.jsonl")
        try Data(lines.utf8).write(to: journalURL)

        let legacyEntry = try await UndoJournal(fileURL: journalURL).entry(id: id)
        XCTAssertEqual(legacyEntry?.hasRecordedOriginalFolder, false)
        let mover = ExclusiveMover(journal: UndoJournal(fileURL: journalURL))
        do {
            _ = try await mover.restore(entryID: id)
            XCTFail("Legacy entry missing originalFolder must fail closed")
        } catch RestoreError.originalFolderNotRecorded { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testPrunePreservesPendingEntriesOlderThanRetentionWindow() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let file = box.downloads.appendingPathComponent("pending.pdf")
        try Data("pending".utf8).write(to: file)
        let (fp, _) = try FileFingerprint.inspect(file)
        let docs = box.downloads.appendingPathComponent("Documents")
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"), maxRetainedEntries: 1, maxRetentionDays: 30)

        let oldDate = Date(timeIntervalSinceNow: -90 * 86_400)
        let pendingID = try await journal.recordIntent(
            batchID: UUID(),
            sourceURL: file,
            destinationDirectory: docs,
            desiredFileName: "pending.pdf",
            fingerprint: fp,
            reason: "Old pending",
            timestamp: oldDate
        )
        try await journal.prune(now: Date())
        let entries = try await journal.entries()
        XCTAssertEqual(entries.map(\.id), [pendingID])
        XCTAssertEqual(entries.first?.status, .pending)
    }

    func testPrunePreservesEntryReferencedByPendingRestore() async throws {
        let box = try makeSandbox()
        defer { box.cleanup() }

        let file = box.downloads.appendingPathComponent("restoring.pdf")
        try Data("restoring".utf8).write(to: file)
        let (fp, _) = try FileFingerprint.inspect(file)
        let docs = box.downloads.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let moved = docs.appendingPathComponent("restoring.pdf")
        try Data("restoring".utf8).write(to: moved)
        let journal = UndoJournal(fileURL: box.support.appendingPathComponent("undo.jsonl"), maxRetainedEntries: 500, maxRetentionDays: 30)

        let oldDate = Date(timeIntervalSinceNow: -90 * 86_400)
        let entryID = try await journal.recordIntent(
            batchID: UUID(),
            sourceURL: file,
            destinationDirectory: docs,
            desiredFileName: "restoring.pdf",
            fingerprint: fp,
            reason: "Old completed",
            timestamp: oldDate
        )
        try await journal.recordDone(id: entryID, actualDestinationURL: moved, timestamp: oldDate)
        let (movedFP, _) = try FileFingerprint.inspect(moved)
        try await journal.beginRestore(id: entryID, from: moved, to: file, fingerprint: movedFP)

        // Past the retention window, but the pending-restore marker still
        // references this entry, so pruning must keep it for reconciliation.
        try await journal.prune(now: Date())
        let entries = try await journal.entries()
        XCTAssertEqual(entries.map(\.id), [entryID])
        XCTAssertEqual(entries.first?.status, .completed)
        let hasPendingRestore = await journal.hasPendingRestore()
        XCTAssertTrue(hasPendingRestore)
    }
}
