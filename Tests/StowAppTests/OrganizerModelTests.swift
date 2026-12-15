import Foundation
import XCTest
@testable import MDMCore
@testable import StowAppSupport
@testable import StowOrganizer

@MainActor
final class OrganizerModelTests: XCTestCase {
    func testSortingChoiceUsesOnlyAvailableAppleModel() {
        XCTAssertNil(OrganizerModel.classifier(enabled: false))
        XCTAssertEqual(OrganizerModel.classifier(enabled: true) != nil, AppleClassificationEngine.isAvailable)
    }

    private struct IsolatedHarness {
        let root: URL
        let support: URL
        let downloads: URL
        let suiteName: String
        let defaults: UserDefaults
        let manager: DownloadManager
        let organizer: OrganizerModel

        @MainActor
        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("StowAppTests-" + UUID().uuidString)
            support = root.appendingPathComponent("Support", isDirectory: true)
            downloads = root.appendingPathComponent("Downloads", isDirectory: true)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            try fm.createDirectory(at: downloads, withIntermediateDirectories: true)

            suiteName = "com.siddhanth.stow.apptests." + UUID().uuidString
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            defaults.set(downloads.path, forKey: "downloadDirectory")

            manager = DownloadManager(supportDirectory: support, defaults: defaults)
            let safety = SafetyGate(configuration: SafetyGateConfiguration(
                knownDownloadCooldown: 0,
                noEvidenceCooldown: 0,
                stabilityInterval: 0,
                stabilitySamples: 1
            ))
            let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
            organizer = OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: root)
            organizer.onboardingComplete = true
        }

        @MainActor
        func cleanup() {
            organizer.pauseWatching()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testRestoreFromHistoryThenUndoRestoresRemainingFile() async throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }
        let files = ["alpha.pdf", "beta.pdf"].map { h.downloads.appendingPathComponent($0) }
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        await h.organizer.recoverAndStart(manager: h.manager)
        h.organizer.pauseWatching()
        await h.organizer.preview(h.downloads)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        await h.organizer.apply([])
        let entries = try await h.organizer.journal.entries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let latest = try XCTUnwrap(entries.last)
        await h.organizer.restore(latest, manager: h.manager)
        XCTAssertEqual(files.filter { FileManager.default.fileExists(atPath: $0.path) }.count, 1)
        await h.organizer.undoLast(manager: h.manager)
        for file in files { XCTAssertEqual(try Data(contentsOf: file), Data(file.lastPathComponent.utf8)) }
        await h.organizer.undoLast(manager: h.manager)
        XCTAssertEqual(h.organizer.message, "No moved files to restore.")
    }

    func testBusyGuardBlocksRestoreApplyUndoAndResolve() async throws {
        let h = try IsolatedHarness()
        defer { Task { @MainActor in h.cleanup() } }

        let file = h.downloads.appendingPathComponent("invoice.pdf")
        try Data("pdf-bytes".utf8).write(to: file)
        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)

        await h.organizer.preview(h.downloads)
        XCTAssertEqual(h.organizer.plan?.items.count, 1)
        await h.organizer.apply([])
        XCTAssertEqual(h.organizer.history.count, 1)
        let movedEntry = try XCTUnwrap(h.organizer.history.first)
        let destPath = try XCTUnwrap(movedEntry.actualDestinationPath)

        // Simulate an active file operation holding the busy lock.
        h.organizer.busy = true
        await h.organizer.restore(movedEntry, manager: h.manager)
        XCTAssertEqual(h.organizer.message, "A file check is running. Please retry in a moment.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destPath))

        await h.organizer.undoLast(manager: h.manager)
        XCTAssertEqual(h.organizer.message, "A file check is running. Please retry in a moment.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destPath))

        let another = h.downloads.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: another)
        let pendingPlan = await h.organizer.planner.preview(in: h.downloads, waitForStability: false)
        h.organizer.plan = pendingPlan
        await h.organizer.apply([])
        XCTAssertEqual(h.organizer.message, "A file check is running. Please retry in a moment.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: another.path))

        let issue = RecoveryIssue(id: UUID(), sourcePath: file.path, destinationPath: destPath, isRestore: false)
        await h.organizer.resolve(issue, manager: h.manager)
        XCTAssertEqual(h.organizer.message, "A file check is running. Please retry in a moment.")

        // Releasing busy allows undoLast to complete cleanly.
        h.organizer.busy = false
        await h.organizer.undoLast(manager: h.manager)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destPath))
    }

    func testRecoverAndStartPausedOnRecoveryIssueThenResolveRestoresWatching() async throws {
        let h = try IsolatedHarness()
        defer { Task { @MainActor in h.cleanup() } }

        let missing = h.downloads.appendingPathComponent("vanished.pdf")
        try Data("gone".utf8).write(to: missing)
        let (fp, _) = try FileFingerprint.inspect(missing)
        let docs = h.downloads.appendingPathComponent("Documents")
        _ = try await h.organizer.journal.recordIntent(
            batchID: UUID(),
            sourceURL: missing,
            destinationDirectory: docs,
            desiredFileName: "vanished.pdf",
            fingerprint: fp,
            reason: "Extension .pdf"
        )
        try FileManager.default.removeItem(at: missing)

        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertFalse(h.organizer.historyRecovered)
        XCTAssertFalse(h.organizer.isWatching)
        XCTAssertEqual(h.organizer.recoveryIssues.count, 1)

        let issue = try XCTUnwrap(h.organizer.recoveryIssues.first)
        await h.organizer.resolve(issue, manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        XCTAssertTrue(h.organizer.isWatching)
        XCTAssertTrue(h.organizer.recoveryIssues.isEmpty)
        let resolvedEntry = try await h.organizer.journal.entry(id: issue.id)
        XCTAssertEqual(resolvedEntry?.status, .failed)
    }

    func testRecoverAndStartPrunesExpiredSettledHistory() async throws {
        let h = try IsolatedHarness()
        defer { Task { @MainActor in h.cleanup() } }

        let sample = h.downloads.appendingPathComponent("old.pdf")
        try Data("old".utf8).write(to: sample)
        let (fp, _) = try FileFingerprint.inspect(sample)
        let docs = h.downloads.appendingPathComponent("Documents")
        let oldDate = Date(timeIntervalSinceNow: -45 * 86_400)
        let oldID = try await h.organizer.journal.recordIntent(
            batchID: UUID(),
            sourceURL: sample,
            destinationDirectory: docs,
            desiredFileName: "old.pdf",
            fingerprint: fp,
            reason: "Extension .pdf",
            timestamp: oldDate
        )
        try await h.organizer.journal.recordDone(
            id: oldID,
            actualDestinationURL: docs.appendingPathComponent("old.pdf"),
            timestamp: oldDate
        )

        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        let remaining = try await h.organizer.journal.entries()
        XCTAssertTrue(remaining.isEmpty)
    }
}
