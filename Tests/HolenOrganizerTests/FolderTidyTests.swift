import Foundation
import HolenCore
import XCTest
@testable import HolenOrganizer

final class FolderTidyTests: XCTestCase {
    private let canonicalFolders = ["Documents", "Images", "Screenshots", "Archives", "Installers", "Others"]

    private func makeSandbox() async throws -> (root: URL, downloads: URL, support: URL, journal: UndoJournal, mover: ExclusiveMover) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderTidyTests-\(UUID().uuidString)", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        for folder in canonicalFolders {
            try FileManager.default.createDirectory(at: downloads.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        for folder in canonicalFolders {
            _ = await mover.approveExistingFolder(downloads.appendingPathComponent(folder, isDirectory: true))
        }
        return (root, downloads, support, journal, mover)
    }

    func testCoherentFolderMovesIntactAndUndoRestoresExactInode() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let kursbuch = sandbox.downloads.appendingPathComponent("A1 Kursbuch", isDirectory: true)
        let nested = kursbuch.appendingPathComponent("Chapter 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("pdf1".utf8).write(to: kursbuch.appendingPathComponent("lesson1.pdf"))
        try Data("pdf2".utf8).write(to: kursbuch.appendingPathComponent("lesson2.pdf"))
        try Data("notes".utf8).write(to: nested.appendingPathComponent("vocab.txt"))

        let originalInode = try FileFingerprint.inspect(kursbuch).fingerprint.inode

        // Read-only plan never moves anything
        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        XCTAssertEqual(plan.items.count, 1)
        let item = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(item.folderName, "A1 Kursbuch")
        XCTAssertEqual(item.suggestedDestinationFolder, "Documents")
        XCTAssertEqual(item.defaultAction, .moveIntact)
        XCTAssertTrue(item.isIncluded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kursbuch.path))

        // Apply intact move
        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertEqual(result.movedFolders.count, 1)
        XCTAssertEqual(result.failures.count, 0)

        let movedURL = sandbox.downloads.appendingPathComponent("Documents/A1 Kursbuch", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kursbuch.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedURL.appendingPathComponent("Chapter 1/vocab.txt").path))
        XCTAssertEqual(try FileFingerprint.inspect(movedURL).fingerprint.inode, originalInode)

        // Undo restores exact folder + inode back to root
        let restoreResult = await sandbox.mover.restoreBatch(batchID: result.batchID)
        XCTAssertEqual(restoreResult.restored.count, 1)
        XCTAssertTrue(restoreResult.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kursbuch.appendingPathComponent("Chapter 1/vocab.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedURL.path))
        XCTAssertEqual(try FileFingerprint.inspect(kursbuch).fingerprint.inode, originalInode)
    }

    func testDumpFolderUnpackSortsEligibleFilesAndRemovesOnlyWhenEmpty() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let inbox = sandbox.downloads.appendingPathComponent("00_Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("report".utf8).write(to: inbox.appendingPathComponent("report.pdf"))
        try Data("photo".utf8).write(to: inbox.appendingPathComponent("photo.png"))
        try Data("zip".utf8).write(to: inbox.appendingPathComponent("bundle.zip"))
        try Data("ds".utf8).write(to: inbox.appendingPathComponent(".DS_Store"))

        var plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        XCTAssertEqual(plan.items.count, 1)
        XCTAssertTrue(plan.items[0].isDumpFolder)
        // User opts into Sort contents
        plan.items[0].selectedAction = .unpackContents

        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertEqual(result.unpackedFiles.count, 3)
        XCTAssertEqual(result.removedEmptyFolders.count, 0)
        XCTAssertEqual(result.keptNonEmptyFolders.count, 1)
        XCTAssertTrue(result.failures.isEmpty)
        // Emptied shell stays on disk so Undo keeps the original (volumeID, inode)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Documents/report.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Images/photo.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Archives/bundle.zip").path))

        // Undo restores every unpacked file back into 00_Inbox
        let restore = await sandbox.mover.restoreBatch(batchID: result.batchID)
        XCTAssertEqual(restore.restored.count, 3)
        XCTAssertTrue(restore.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("report.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("photo.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("bundle.zip").path))
    }

    func testDumpFolderWithSkippedBundleStaysOnDisk() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let inbox = sandbox.downloads.appendingPathComponent("00_Inbox", isDirectory: true)
        let appBundle = inbox.appendingPathComponent("Helper.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
        try Data("doc".utf8).write(to: inbox.appendingPathComponent("notes.pdf"))

        var plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        XCTAssertEqual(plan.items.count, 1)
        plan.items[0].selectedAction = .unpackContents

        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertEqual(result.unpackedFiles.count, 1)
        XCTAssertEqual(result.removedEmptyFolders.count, 0)
        XCTAssertEqual(result.keptNonEmptyFolders.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: appBundle.path))
    }

    func testSafetyExclusionsNeverTouchBundlesGitReposSymlinksOrCanonicalFolders() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let fm = FileManager.default
        let appBundle = sandbox.downloads.appendingPathComponent("Dash.app", isDirectory: true)
        let xcodeProj = sandbox.downloads.appendingPathComponent("Demo.xcodeproj", isDirectory: true)
        let gitRepo = sandbox.downloads.appendingPathComponent("my-repo", isDirectory: true)
        let hidden = sandbox.downloads.appendingPathComponent(".secret", isDirectory: true)
        let targetDir = sandbox.root.appendingPathComponent("Outside", isDirectory: true)
        let symlink = sandbox.downloads.appendingPathComponent("LinkedFolder")

        try fm.createDirectory(at: appBundle, withIntermediateDirectories: true)
        try fm.createDirectory(at: xcodeProj, withIntermediateDirectories: true)
        try fm.createDirectory(at: gitRepo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: targetDir)

        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)

        // Canonical folders (Documents, Images, Screenshots, Archives, Installers, Others) never appear
        let names = Set(plan.items.map(\.folderName))
        for canonical in canonicalFolders {
            XCTAssertFalse(names.contains(canonical))
        }

        // Bundles and Git repos are locked to keepAtRoot and excluded
        for protected in ["Dash.app", "Demo.xcodeproj", "my-repo"] {
            let item = try XCTUnwrap(plan.items.first(where: { $0.folderName == protected }))
            XCTAssertTrue(item.isActionLocked)
            XCTAssertEqual(item.selectedAction, .keepAtRoot)
            XCTAssertFalse(item.isIncluded)
        }
        XCTAssertTrue(plan.actionableItems.isEmpty)

        // Hidden and symlink are skipped automatically
        let skippedNames = Set(plan.skipped.map { $0.sourceURL.lastPathComponent })
        XCTAssertTrue(skippedNames.contains(".secret"))
        XCTAssertTrue(skippedNames.contains("LinkedFolder"))
    }

    func testFolderCollisionAppendsSuffixEvenWithDotsInName() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let existing = sandbox.downloads.appendingPathComponent("Documents/v1.0 Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: existing.appendingPathComponent("old.pdf"))

        let incoming = sandbox.downloads.appendingPathComponent("v1.0 Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: incoming.appendingPathComponent("new.pdf"))

        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertEqual(result.movedFolders.count, 1)
        XCTAssertTrue(result.movedFolders[0].collided)
        XCTAssertEqual(result.movedFolders[0].destinationURL.lastPathComponent, "v1.0 Notes (2)")

        // Original folder untouched, new folder preserved alongside
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.appendingPathComponent("old.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Documents/v1.0 Notes (2)/new.pdf").path))
    }

    func testUndoFailsClosedWhenMovedFolderReplaced() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let folder = sandbox.downloads.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("doc".utf8).write(to: folder.appendingPathComponent("spec.pdf"))

        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        let movedURL = result.movedFolders[0].destinationURL

        // Simulate user deleting and replacing moved folder with a different folder
        try FileManager.default.removeItem(at: movedURL)
        try FileManager.default.createDirectory(at: movedURL, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: movedURL.appendingPathComponent("other.pdf"))

        let restore = await sandbox.mover.restoreBatch(batchID: result.batchID)
        XCTAssertTrue(restore.restored.isEmpty)
        XCTAssertEqual(restore.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedURL.appendingPathComponent("other.pdf").path))
    }

    func testMoveDirectoryRequiresApprovalAndGuardsTorrentStaging() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let folder = sandbox.downloads.appendingPathComponent("Lecture Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: folder.appendingPathComponent("week1.pdf"))
        let fp = try FileFingerprint.inspect(folder).fingerprint

        // Unapproved existing destination folder must require approval
        let unapprovedDest = sandbox.downloads.appendingPathComponent("Unapproved", isDirectory: true)
        try FileManager.default.createDirectory(at: unapprovedDest, withIntermediateDirectories: true)
        let outcome = try await sandbox.mover.moveDirectory(
            from: folder,
            toDirectory: unapprovedDest,
            desiredName: "Lecture Notes",
            expectedFingerprint: fp,
            batchID: UUID(),
            reason: "test"
        )
        XCTAssertEqual(outcome, .requiresFolderApproval(folder: unapprovedDest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))

        // Torrent staging destination must be rejected
        let stagingDest = sandbox.downloads.appendingPathComponent(TorrentStagingGuard.hiddenStagingDirectoryName, isDirectory: true)
        do {
            _ = try await sandbox.mover.moveDirectory(
                from: folder,
                toDirectory: stagingDest,
                desiredName: "Lecture Notes",
                expectedFingerprint: fp,
                batchID: UUID(),
                reason: "test"
            )
            XCTFail("Expected torrentStagingExcluded error")
        } catch MoverError.torrentStagingExcluded {
            // Expected
        }
    }

    func testDirectoryRestoreHandlesDottedNamesAndFinderMtimeChange() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let folder = sandbox.downloads.appendingPathComponent("v1.0 Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("doc".utf8).write(to: folder.appendingPathComponent("spec.pdf"))
        let originalInode = try FileFingerprint.inspect(folder).fingerprint.inode

        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertEqual(result.movedFolders.count, 1)
        let movedURL = result.movedFolders[0].destinationURL

        // Simulate Finder browsing the moved folder (writes .DS_Store, bumps directory mtime)
        try Data("ds".utf8).write(to: movedURL.appendingPathComponent(".DS_Store"))

        // Simulate an existing folder at the original path so restore must suffix cleanly
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let restore = await sandbox.mover.restoreBatch(batchID: result.batchID)
        XCTAssertEqual(restore.restored.count, 1)
        XCTAssertTrue(restore.failures.isEmpty)
        XCTAssertEqual(restore.restored[0].restoredURL.lastPathComponent, "v1.0 Notes (restored)")
        XCTAssertEqual(try FileFingerprint.inspect(restore.restored[0].restoredURL).fingerprint.inode, originalInode)
    }

    func testExistingDestinationDirectoriesAndApprovalHelper() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let notes = sandbox.downloads.appendingPathComponent("Course Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: notes.appendingPathComponent("ch1.pdf"))

        let plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: canonicalFolders)
        let destinations = plan.existingDestinationDirectories()
        XCTAssertEqual(destinations.map(\.lastPathComponent), ["Documents"])

        let unapproved = sandbox.downloads.appendingPathComponent("UnapprovedTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: unapproved, withIntermediateDirectories: true)
        let before = await sandbox.mover.isExistingFolderApproved(unapproved)
        XCTAssertFalse(before)
        _ = await sandbox.mover.approveExistingFolder(unapproved)
        let after = await sandbox.mover.isExistingFolderApproved(unapproved)
        XCTAssertTrue(after)
    }

    func testMissingOthersNeverFallsBackToInstallersAndProtectsCanonicalFolders() async throws {
        let sandbox = try await makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let fm = FileManager.default
        // Reproduce live sort-policy.json shape where "Installers" is first and "Others" is absent.
        let allowedWithoutOthers = ["Installers", "Documents", "Images", "Archives"]

        // Canonical folders absent from allowedWithoutOthers must NEVER be moved.
        for name in ["Others", "Video", "Music", "Audio", "Screenshots", "Code"] {
            try fm.createDirectory(at: sandbox.downloads.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        }

        // Mixed/unmatched folder must fall back to "Others", NEVER "Installers".
        let mixed = sandbox.downloads.appendingPathComponent("Misc Stuff", isDirectory: true)
        try fm.createDirectory(at: mixed, withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: mixed.appendingPathComponent("unknown.xyz"))
        try Data("audio".utf8).write(to: mixed.appendingPathComponent("track.flac"))

        // Dump folder with audio/avif files unpacked must fall back to "Others", NEVER "Installers".
        let inbox = sandbox.downloads.appendingPathComponent("00_Inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("wav".utf8).write(to: inbox.appendingPathComponent("clip.wav"))
        try Data("mp3".utf8).write(to: inbox.appendingPathComponent("song.mp3"))
        try Data("avif".utf8).write(to: inbox.appendingPathComponent("photo.avif"))

        var plan = FolderTidyPlanner.plan(in: sandbox.downloads, allowedFolders: allowedWithoutOthers)
        let plannedNames = Set(plan.items.map(\.folderName))

        for protected in ["Others", "Video", "Music", "Audio", "Screenshots", "Code", "Installers", "Documents", "Images", "Archives"] {
            XCTAssertFalse(plannedNames.contains(protected), "\(protected) must never be scheduled to move")
        }

        let mixedItem = try XCTUnwrap(plan.items.first(where: { $0.folderName == "Misc Stuff" }))
        XCTAssertEqual(mixedItem.suggestedDestinationFolder, "Others")

        let inboxIndex = try XCTUnwrap(plan.items.firstIndex(where: { $0.folderName == "00_Inbox" }))
        plan.items[inboxIndex].selectedAction = .unpackContents
        // Exclude Misc Stuff so we specifically verify unpack destination routing.
        if let mixedIdx = plan.items.firstIndex(where: { $0.folderName == "Misc Stuff" }) {
            plan.items[mixedIdx].isIncluded = false
        }

        let result = await FolderTidyPlanner.apply(plan: plan, mover: sandbox.mover, journal: sandbox.journal)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.unpackedFiles.count, 3)
        for move in result.unpackedFiles {
            XCTAssertNotEqual(
                move.destinationURL.deletingLastPathComponent().lastPathComponent,
                "Installers",
                "Unpacked file \(move.sourceURL.lastPathComponent) must never fall back to Installers"
            )
            XCTAssertEqual(
                move.destinationURL.deletingLastPathComponent().lastPathComponent,
                "Others"
            )
        }
    }
}
