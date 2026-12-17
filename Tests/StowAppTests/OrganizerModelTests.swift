import Foundation
import XCTest
@testable import MDMCore
@testable import StowAppSupport
@testable import StowOrganizer

@MainActor
final class OrganizerModelTests: XCTestCase {
    func testRecentDirectoryMigrationMovesContentsIntoFreshHolenFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("StowAppTests-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let old = support.appendingPathComponent("Recent Downloads", isDirectory: true)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["a.zip", "b.pdf", "Icon\r", ".DS_Store"] {
            try Data(name.utf8).write(to: old.appendingPathComponent(name))
        }
        let unrelated = RecentHardlinkEntry(
            originalPath: "/elsewhere/x.zip",
            linkPath: "/elsewhere/Recent Downloads/x.zip",
            fingerprint: FileFingerprint(volumeID: 1, inode: 9, size: 3, mtimeNanoseconds: 4),
            addedAt: Date(timeIntervalSince1970: 1_700_000_002)
        )
        let entries = [
            RecentHardlinkEntry(
                originalPath: "/Downloads/a.zip",
                linkPath: old.appendingPathComponent("a.zip").path,
                fingerprint: FileFingerprint(volumeID: 1, inode: 2, size: 3, mtimeNanoseconds: 4),
                addedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            unrelated,
        ]
        let indexURL = support.appendingPathComponent("recent-index.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries).write(to: indexURL, options: .atomic)

        let result = OrganizerModel.migratedRecentDirectory(support: support)
        XCTAssertEqual(result.lastPathComponent, "Holen")
        let moved = try fm.contentsOfDirectory(at: result, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted()
        XCTAssertEqual(moved, ["Icon\r", "a.zip", "b.pdf"])
        XCTAssertFalse(fm.fileExists(atPath: old.appendingPathComponent("a.zip").path))
        XCTAssertTrue(fm.fileExists(atPath: old.appendingPathComponent(".DS_Store").path))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let patched = try decoder.decode([RecentHardlinkEntry].self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(patched[0].linkPath, result.appendingPathComponent("a.zip").path)
        XCTAssertEqual(patched[1].linkPath, unrelated.linkPath)

        // Idempotent: a second pass leaves the new folder untouched.
        let second = OrganizerModel.migratedRecentDirectory(support: support)
        XCTAssertEqual(second, result)
        let stillMoved = try fm.contentsOfDirectory(at: result, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted()
        XCTAssertEqual(stillMoved, moved)
    }

    func testMatchingDownloadIDsExactThenFilenameFallback() {
        let dirA = URL(fileURLWithPath: "/tmp/holen-a", isDirectory: true)
        let dirB = URL(fileURLWithPath: "/tmp/holen-b", isDirectory: true)
        let first = Download(source: .direct(URL(string: "https://example.com/report.pdf")!, referrer: nil), fileName: "report.pdf", directory: dirA)
        let second = Download(source: .direct(URL(string: "https://example.com/report.pdf")!, referrer: nil), fileName: "report.pdf", directory: dirB)
        let other = Download(source: .direct(URL(string: "https://example.com/notes.txt")!, referrer: nil), fileName: "notes.txt", directory: dirA)
        let downloads = [first, second, other]

        // Exact destination path selects only that download.
        XCTAssertEqual(OrganizerModel.matchingDownloadIDs(paths: [dirB.appendingPathComponent("report.pdf").path], in: downloads), [second.id])
        // Unknown directory falls back to filename (Recent hardlink case).
        XCTAssertEqual(OrganizerModel.matchingDownloadIDs(paths: ["/elsewhere/report.pdf"], in: downloads), [first.id, second.id])
        // Unknown file matches nothing.
        XCTAssertTrue(OrganizerModel.matchingDownloadIDs(paths: ["/elsewhere/nope.bin"], in: downloads).isEmpty)
    }

    func testOpenInHolenWorkflowTemplateIsValid() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let contents = root.appendingPathComponent("Resources/QuickActions/Open in Holen.workflow/Contents")
        let infoObject = try PropertyListSerialization.propertyList(from: Data(contentsOf: contents.appendingPathComponent("Info.plist")), format: nil)
        let info = try XCTUnwrap(infoObject as? [String: Any])
        let services = try XCTUnwrap(info["NSServices"] as? [[String: Any]])
        let menuItem = try XCTUnwrap(services.first?["NSMenuItem"] as? [String: Any])
        XCTAssertEqual(menuItem["default"] as? String, "Open in Holen")

        let docObject = try PropertyListSerialization.propertyList(from: Data(contentsOf: contents.appendingPathComponent("document.wflow")), format: nil)
        let doc = try XCTUnwrap(docObject as? [String: Any])
        let actions = try XCTUnwrap(doc["actions"] as? [[String: Any]])
        let action = try XCTUnwrap(actions.first?["action"] as? [String: Any])
        let params = try XCTUnwrap(action["ActionParameters"] as? [String: Any])
        let command = try XCTUnwrap(params["COMMAND_STRING"] as? String)
        XCTAssertTrue(command.contains("holen://open-file?path="))
        XCTAssertEqual((params["inputMethod"] as? NSNumber)?.intValue, 1)
    }

    func testSortingChoiceUsesOnlyAvailableAppleModel() {
        XCTAssertNil(OrganizerModel.classifier(enabled: false))
        XCTAssertEqual(OrganizerModel.classifier(enabled: true) != nil, AppleClassificationEngine.isAvailable)
    }

    func testAutomationPreferencesUseInjectedDefaultsSuite() throws {
        // Regression: Settings writes to the injected suite (isolated in
        // test mode); the model must read automation prefs from there.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("StowAppTests-" + UUID().uuidString)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suiteName = "com.siddhanth.stow.apptests." + UUID().uuidString
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        suite.set(downloads.path, forKey: "downloadDirectory")
        suite.set(true, forKey: OrganizerModel.autoExtractArchivesKey)
        defer {
            suite.removePersistentDomain(forName: suiteName)
            try? fm.removeItem(at: root)
        }
        let manager = DownloadManager(supportDirectory: support, defaults: suite)
        let safety = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
        let organizer = OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: root, defaults: suite)
        XCTAssertTrue(organizer.defaults.bool(forKey: OrganizerModel.autoExtractArchivesKey))

        let custom = [CategoryAgingRule(folder: "Installers", untouchedDays: 7, action: .trash)]
        organizer.saveAgingRules(custom)
        let reloaded = OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: root, defaults: suite)
        XCTAssertEqual(reloaded.agingRules, custom)
    }

    func testDeleteDownloadsTrashesFileAndDropsRecentLink() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("StowAppTests-" + UUID().uuidString)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suiteName = "com.siddhanth.stow.apptests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(downloads.path, forKey: "downloadDirectory")
        let fileName = "delete-me-\(UUID().uuidString).txt"
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? fm.removeItem(at: root)
            let trash = fm.urls(for: .trashDirectory, in: .userDomainMask)[0]
            try? fm.removeItem(at: trash.appendingPathComponent(fileName))
        }

        // Seed downloads.json with one completed download, as a finished transfer leaves it.
        var seeded = Download(
            source: .direct(URL(string: "https://example.com/\(fileName)")!, referrer: nil),
            fileName: fileName,
            directory: downloads
        )
        seeded.status = .completed
        try JSONEncoder().encode([seeded]).write(to: support.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(supportDirectory: support, defaults: defaults)
        XCTAssertEqual(manager.downloads.map(\.id), [seeded.id])

        let safety = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
        let organizer = OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: root)
        defer { organizer.pauseWatching() }

        let file = downloads.appendingPathComponent(fileName)
        try Data("delete me".utf8).write(to: file)
        _ = try await organizer.recent.add(originalURL: file)
        let entriesBefore = await organizer.recent.entries()
        XCTAssertEqual(entriesBefore.count, 1)

        organizer.deleteDownloads([seeded.id], manager: manager)

        XCTAssertTrue(manager.downloads.isEmpty, "row removed from the list")
        XCTAssertFalse(fm.fileExists(atPath: file.path), "Delete must also trash the downloaded file")
        var entriesAfter = await organizer.recent.entries()
        for _ in 0..<100 where !entriesAfter.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            entriesAfter = await organizer.recent.entries()
        }
        XCTAssertTrue(entriesAfter.isEmpty, "Recent Downloads link dropped so the file is not still reachable from the Dock")
    }

    func testRecoverAndStartRebuildsRecentLinksAndPreservesWatcherOnlyEntries() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("StowAppTests-" + UUID().uuidString)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suiteName = "com.siddhanth.stow.apptests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(downloads.path, forKey: "downloadDirectory")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? fm.removeItem(at: root)
        }

        // A download Holen finished in a previous session: completed
        // record + file on disk, but no Recent link (app quit mid-add).
        let managerFileName = "finished-\(UUID().uuidString).txt"
        var seeded = Download(
            source: .direct(URL(string: "https://example.com/\(managerFileName)")!, referrer: nil),
            fileName: managerFileName,
            directory: downloads
        )
        seeded.status = .completed
        seeded.finishedAt = Date()
        try JSONEncoder().encode([seeded]).write(to: support.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(supportDirectory: support, defaults: defaults)

        let safety = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let metadata = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))
        let organizer = OrganizerModel(support: support, safety: safety, metadata: metadata, manager: manager, testRoot: root)
        defer { organizer.pauseWatching() }
        organizer.onboardingComplete = true

        let managerFile = downloads.appendingPathComponent(managerFileName)
        try Data("finished-bytes".utf8).write(to: managerFile)
        let watcherDir = downloads.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: watcherDir, withIntermediateDirectories: true)
        let watcherFile = watcherDir.appendingPathComponent("watcher-sorted.pdf")
        try Data("watcher-bytes".utf8).write(to: watcherFile)
        _ = try await organizer.recent.add(originalURL: watcherFile)
        let entriesBeforeRecovery = await organizer.recent.entries()
        XCTAssertEqual(entriesBeforeRecovery.count, 1)

        await organizer.recoverAndStart(manager: manager)
        organizer.pauseWatching()

        let entries = await organizer.recent.entries()
        XCTAssertEqual(entries.count, 2)
        let inodes = Set(entries.map(\.fingerprint.inode))
        XCTAssertTrue(inodes.contains(try FileFingerprint.inspect(managerFile).fingerprint.inode))
        XCTAssertTrue(inodes.contains(try FileFingerprint.inspect(watcherFile).fingerprint.inode))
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

    func testWatchingRequestedBeforeRecoveryArmsWhenRecoveryFinishes() async throws {
        let h = try IsolatedHarness()
        defer { Task { @MainActor in h.cleanup() } }
        // Fresh-install order: onboarding finishes while undo-history
        // recovery is still in flight. The watching request must be
        // recorded, not silently dropped, and arm deterministically as soon
        // as recovery completes (organizer + torrent pickup both follow
        // onWatchedRootsChanged).
        h.organizer.onboardingComplete = false
        var watchedRootEvents: [[String]] = []
        h.organizer.onWatchedRootsChanged = { watchedRootEvents.append($0.map(\.path)) }
        h.organizer.onboardingComplete = true
        h.organizer.requestAutomaticSorting(manager: h.manager)
        XCTAssertTrue(h.organizer.watchingRequested)
        XCTAssertFalse(h.organizer.isWatching)
        XCTAssertFalse(h.organizer.historyRecovered)

        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        XCTAssertTrue(h.organizer.isWatching)
        XCTAssertTrue(watchedRootEvents.contains([h.manager.downloadDirectory.path]))

        // Pausing clears the recorded intent immediately.
        h.organizer.pauseWatching()
        XCTAssertFalse(h.organizer.watchingRequested)
        XCTAssertFalse(h.organizer.isWatching)
    }

    func testWatchingArmsAfterOnboardingWhenRecoveryFinishedFirst() async throws {
        let h = try IsolatedHarness()
        defer { Task { @MainActor in h.cleanup() } }
        // Opposite order: recovery completes before onboarding finishes.
        // Watching must not arm during onboarding, then must arm on finish.
        h.organizer.onboardingComplete = false
        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        XCTAssertFalse(h.organizer.watchingRequested)
        XCTAssertFalse(h.organizer.isWatching)

        h.organizer.onboardingComplete = true
        h.organizer.requestAutomaticSorting(manager: h.manager)
        XCTAssertTrue(h.organizer.watchingRequested)
        XCTAssertTrue(h.organizer.isWatching)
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
        XCTAssertFalse(h.organizer.busy)
        XCTAssertEqual(h.organizer.message?.contains("Sorting is paused because undo history could not be recovered"), true)
        XCTAssertEqual(h.organizer.recoveryIssues.count, 1)

        let issue = try XCTUnwrap(h.organizer.recoveryIssues.first)
        await h.organizer.resolve(issue, manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        XCTAssertTrue(h.organizer.isWatching)
        XCTAssertFalse(h.organizer.busy)
        XCTAssertNil(h.organizer.message)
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

    func testPreviewWhileBusyKeepsPlanAndBusyState() async throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }

        try Data("one".utf8).write(to: h.downloads.appendingPathComponent("one.pdf"))
        await h.organizer.recoverAndStart(manager: h.manager)
        h.organizer.pauseWatching()
        await h.organizer.preview(h.downloads)
        let planID = h.organizer.plan?.id
        XCTAssertEqual(h.organizer.plan?.items.count, 1)
        XCTAssertFalse(h.organizer.busy)

        try Data("two".utf8).write(to: h.downloads.appendingPathComponent("two.pdf"))
        h.organizer.busy = true
        await h.organizer.preview(h.downloads)
        XCTAssertEqual(h.organizer.plan?.id, planID)
        XCTAssertEqual(h.organizer.plan?.items.count, 1)
        XCTAssertTrue(h.organizer.busy, "Preview must not clear another operation's busy state")
    }

    func testApplyUndoAndWatchBlockedWhileHistoryUnrecovered() async throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }

        let file = h.downloads.appendingPathComponent("blocked.pdf")
        try Data("blocked".utf8).write(to: file)
        XCTAssertFalse(h.organizer.historyRecovered)
        h.organizer.plan = await h.organizer.planner.preview(in: h.downloads, waitForStability: false)

        await h.organizer.apply([])
        XCTAssertEqual(h.organizer.message, "Resolve the interrupted file operation before continuing.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(h.organizer.busy)

        await h.organizer.undoLast(manager: h.manager)
        XCTAssertEqual(h.organizer.message, "Resolve the interrupted file operation before continuing.")
        XCTAssertFalse(h.organizer.busy)

        h.organizer.startAutomaticSorting(manager: h.manager)
        XCTAssertTrue(h.organizer.message?.contains("Sorting is paused") == true)
        XCTAssertFalse(h.organizer.isWatching)
    }

    func testRestoreLastFileDoesNotHijackTextUndo() throws {
        // Regression (I-10): Cmd+Z must undo text in focused fields. The
        // Restore Last File command lives on Cmd+Option+Z beside the
        // standard (untouched) Undo/Redo group.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: repoRoot.appendingPathComponent("Sources/Stow/StowApp.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("CommandGroup(replacing: .undoRedo)"), "Standard text Undo/Redo must not be replaced")
        XCTAssertTrue(source.contains("CommandGroup(after: .undoRedo)"))
        XCTAssertTrue(source.contains(".keyboardShortcut(\"z\", modifiers: [.command, .option])"))
    }

    func testWindowPlacementCentersSettingsOnSidecarScreen() {
        // Regression (I-15): Settings centers on the visible frame of the
        // screen hosting the Holen window (Sidecar at x>=1800), not the main display.
        let frame = WindowPlacement.centeredFrame(
            size: CGSize(width: 620, height: 520),
            in: CGRect(x: 1800, y: 0, width: 1530, height: 1147)
        )
        XCTAssertEqual(frame.origin.x, 2255, accuracy: 0.5)
        XCTAssertEqual(frame.origin.y, 313.5, accuracy: 0.5)
        let oversized = WindowPlacement.centeredFrame(
            size: CGSize(width: 2000, height: 1300),
            in: CGRect(x: 1800, y: 0, width: 1530, height: 1147)
        )
        XCTAssertEqual(oversized.origin.x, 1800, accuracy: 0.5)
        XCTAssertEqual(oversized.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(oversized.width, 1530, accuracy: 0.5)
        XCTAssertEqual(oversized.height, 1147, accuracy: 0.5)
    }

    func testApplySummaryIncludesConcreteSkipReasons() {
        let fingerprint = FileFingerprint(volumeID: 1, inode: 2, size: 3, mtimeNanoseconds: 0)
        let root = URL(fileURLWithPath: "/tmp")
        func item(_ name: String) -> SweepPlanItem {
            SweepPlanItem(
                sourceURL: root.appendingPathComponent(name),
                destinationDirectory: root.appendingPathComponent("Reports", isDirectory: true),
                destinationFolderName: "Reports",
                reason: "AI suggestion",
                fingerprint: fingerprint
            )
        }
        let result = SweepApplyResult(
            batchID: UUID(),
            moved: [],
            skippedExcluded: [item("note.txt")],
            skippedGateOrChanged: [SkippedPlanItem(sourceURL: root.appendingPathComponent("report.pdf"), reason: "Still changing — Holen is waiting to see if it settles")],
            skippedAwaitingFolderApproval: [item("invoice.pdf")],
            failures: []
        )
        let text = OrganizerModel.applySummary(result: result, pruned: true)
        XCTAssertTrue(text.contains("Moved 0 files. Skipped 3. Failed 0."), text)
        XCTAssertTrue(text.contains("report.pdf — Still changing"), text)
        XCTAssertTrue(text.contains("invoice.pdf — needs approval for Reports"), text)
        XCTAssertTrue(text.contains("note.txt — excluded in preview"), text)
    }

    func testApplyMessageNamesFilesSkippedForFolderApproval() async throws {
        // Regression (I-07): applying an unapproved-folder preview must say
        // which files were skipped and why, not just "Skipped 2".
        let h = try IsolatedHarness()
        defer { h.cleanup() }
        let documents = h.downloads.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: documents.appendingPathComponent("existing.pdf"))
        let first = h.downloads.appendingPathComponent("alpha.pdf")
        let second = h.downloads.appendingPathComponent("beta.pdf")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)

        await h.organizer.recoverAndStart(manager: h.manager)
        h.organizer.pauseWatching()
        await h.organizer.preview(h.downloads)
        XCTAssertEqual(h.organizer.plan?.items.count, 2)
        XCTAssertTrue((h.organizer.plan?.items.allSatisfy(\.requiresFolderApproval)) ?? false)

        await h.organizer.apply([])
        let message = try XCTUnwrap(h.organizer.message)
        XCTAssertTrue(message.contains("Moved 0 files. Skipped 2. Failed 0."), message)
        XCTAssertTrue(message.contains("alpha.pdf — needs approval for Documents"), message)
        XCTAssertTrue(message.contains("beta.pdf — needs approval for Documents"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testDismissMessageClearsMessageAndRestoreAction() async throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }

        try Data("dismiss".utf8).write(to: h.downloads.appendingPathComponent("dismiss.pdf"))
        await h.organizer.recoverAndStart(manager: h.manager)
        h.organizer.pauseWatching()
        await h.organizer.preview(h.downloads)
        await h.organizer.apply([])
        XCTAssertTrue(h.organizer.showRestoreAction)
        XCTAssertNotNil(h.organizer.message)

        h.organizer.dismissMessage()
        XCTAssertNil(h.organizer.message)
        XCTAssertFalse(h.organizer.showRestoreAction)
    }

    func testLegacyUndoEntryFailsClosedWithPlainMessage() async throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }

        let docs = h.downloads.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let movedFile = docs.appendingPathComponent("legacy.pdf")
        try Data("legacy-data".utf8).write(to: movedFile)
        let (fp, _) = try FileFingerprint.inspect(movedFile)
        let id = UUID()
        let batchID = UUID()
        let source = h.downloads.appendingPathComponent("legacy.pdf")
        let fpJSON = String(decoding: try JSONEncoder().encode(fp), as: UTF8.self)
        let ts = "2026-12-01T10:00:00Z"
        let lines = [
            "{\"batchID\":\"\(batchID.uuidString)\",\"desiredFileName\":\"legacy.pdf\",\"fingerprint\":\(fpJSON),\"id\":\"\(id.uuidString)\",\"kind\":\"intent\",\"plannedDestinationDirectory\":\"\(docs.path)\",\"reason\":\"Legacy test\",\"sourcePath\":\"\(source.path)\",\"timestamp\":\"\(ts)\"}",
            "{\"actualDestinationPath\":\"\(movedFile.path)\",\"id\":\"\(id.uuidString)\",\"kind\":\"done\",\"timestamp\":\"\(ts)\"}",
        ].joined(separator: "\n") + "\n"
        try Data(lines.utf8).write(to: h.organizer.journal.fileURL)

        await h.organizer.recoverAndStart(manager: h.manager)
        XCTAssertTrue(h.organizer.historyRecovered)
        await h.organizer.refreshHistory()
        let legacy = try XCTUnwrap(h.organizer.history.first { $0.id == id })
        XCTAssertFalse(legacy.hasRecordedOriginalFolder)

        await h.organizer.restore(legacy, manager: h.manager)
        XCTAssertEqual(
            h.organizer.message,
            "This older undo entry does not record the original folder, so Holen cannot restore it safely. The file has not been moved."
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(h.organizer.busy)
    }

    // MARK: - Wave 2 craft & safety polish

    func testAddURLMediaGuardNeverProbesVideoWhileMediaOff() {
        // Video page + Media OFF must never reach catalog/resolveExecutable.
        XCTAssertEqual(AddURLMediaGuard.action(isVideoPage: true, mediaEnabled: false), .needsMediaEnabled)
        XCTAssertFalse(AddURLMediaGuard.shouldProbe(isVideoPage: true, mediaEnabled: false))
        XCTAssertTrue(AddURLMediaGuard.requiresMediaSettings(isVideoPage: true, mediaEnabled: false))
        // Video page + Media ON probes qualities as before.
        XCTAssertEqual(AddURLMediaGuard.action(isVideoPage: true, mediaEnabled: true), .probeQualities)
        XCTAssertTrue(AddURLMediaGuard.shouldProbe(isVideoPage: true, mediaEnabled: true))
        XCTAssertFalse(AddURLMediaGuard.requiresMediaSettings(isVideoPage: true, mediaEnabled: true))
        // Ordinary file links download directly regardless of Media.
        XCTAssertEqual(AddURLMediaGuard.action(isVideoPage: false, mediaEnabled: false), .directDownload)
        XCTAssertEqual(AddURLMediaGuard.action(isVideoPage: false, mediaEnabled: true), .directDownload)
        XCTAssertFalse(AddURLMediaGuard.shouldProbe(isVideoPage: false, mediaEnabled: true))
    }

    func testMediaErrorAndExtensionCopyUseHolenName() throws {
        XCTAssertEqual(
            MediaError.extractionFailed("Unsupported URL: https://example.com/watch").errorDescription,
            "Holen can't find a downloadable video on this page"
        )
        XCTAssertEqual(
            MediaError.extractionFailed("CERTIFICATE_VERIFY_FAILED up.example").errorDescription,
            "This site's security certificate isn't trusted by macOS, so Holen won't download from it"
        )
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let api = try String(contentsOf: repoRoot.appendingPathComponent("Sources/MDMCore/ExtensionAPI.swift"), encoding: .utf8)
        XCTAssertTrue(api.contains("Holen could not reach this URL"))
        XCTAssertFalse(api.contains("Stow could not reach this URL"))
    }

    func testWindowPlacementTargetsMainWindowScreenThenMouseThenMain() {
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1147)
        let sidecar = CGRect(x: 1800, y: 0, width: 1530, height: 1147)
        let screens = [main, sidecar]
        // Main Holen window on the Sidecar wins even when the mouse is on the main display.
        XCTAssertEqual(
            WindowPlacement.targetScreenFrame(
                mainWindowFrame: CGRect(x: 2200, y: 300, width: 900, height: 600),
                screenFrames: screens, mouseLocation: CGPoint(x: 100, y: 100), mainScreenFrame: main),
            sidecar)
        // No main window frame: the screen under the mouse wins.
        XCTAssertEqual(
            WindowPlacement.targetScreenFrame(
                mainWindowFrame: nil,
                screenFrames: screens, mouseLocation: CGPoint(x: 2000, y: 100), mainScreenFrame: main),
            sidecar)
        // Neither: fall back to the main screen.
        XCTAssertEqual(
            WindowPlacement.targetScreenFrame(
                mainWindowFrame: nil,
                screenFrames: screens, mouseLocation: CGPoint(x: -500, y: -500), mainScreenFrame: main),
            main)
        // A main window whose centre is off every screen falls through to the mouse screen.
        XCTAssertEqual(
            WindowPlacement.targetScreenFrame(
                mainWindowFrame: CGRect(x: -900, y: 0, width: 100, height: 100),
                screenFrames: screens, mouseLocation: CGPoint(x: 2000, y: 100), mainScreenFrame: main),
            sidecar)
        XCTAssertEqual(WindowPlacement.screenFrame(containing: CGPoint(x: 1800, y: 0), in: screens), sidecar)
        XCTAssertEqual(WindowPlacement.screenFrame(containing: CGPoint(x: 1799, y: 0), in: screens), main)
        XCTAssertNil(WindowPlacement.screenFrame(containing: CGPoint(x: -1, y: 0), in: screens))
    }

    func testPendingMainActionRequestConsumeAndReplace() throws {
        let h = try IsolatedHarness()
        defer { h.cleanup() }
        XCTAssertNil(h.organizer.pendingMainAction)
        XCTAssertNil(h.organizer.consumePendingMainAction())

        h.organizer.requestMainAction(.showTidy)
        XCTAssertEqual(h.organizer.pendingMainAction, .showTidy)
        XCTAssertEqual(h.organizer.consumePendingMainAction(), .showTidy)
        XCTAssertNil(h.organizer.pendingMainAction, "Consumed actions must not fire twice")
        XCTAssertNil(h.organizer.consumePendingMainAction())

        // Latest request wins before MainView mounts.
        h.organizer.requestMainAction(.showTidy)
        h.organizer.requestMainAction(.showOnboarding)
        XCTAssertEqual(h.organizer.consumePendingMainAction(), .showOnboarding)
        XCTAssertNil(h.organizer.pendingMainAction)
    }
}
