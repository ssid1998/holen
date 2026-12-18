import Foundation
import XCTest
@testable import HolenOrganizer

private final class FirstRunSandbox {
    let root: URL
    let downloads: URL
    let support: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FirstRunSortTests-" + UUID().uuidString)
        root = base
        downloads = base.appendingPathComponent("Downloads")
        support = base.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func writeFile(name: String, contents: String = "sample-payload", old: Bool = true) throws -> URL {
        let url = downloads.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        if old {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: url.path)
        }
        return url
    }
}

final class FirstRunCensusTests: XCTestCase {
    private func makePlanner(for sandbox: FirstRunSandbox, configuration: Layer1Configuration = .default) -> SweepPlanner {
        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let journal = UndoJournal(fileURL: sandbox.support.appendingPathComponent("undo.jsonl"))
        return SweepPlanner(
            safetyGate: gate,
            mover: ExclusiveMover(journal: journal, safetyGate: gate),
            metadataStore: SourceMetadataStore(),
            configuration: configuration,
            policyStateURL: sandbox.support.appendingPathComponent("sort-policy.json")
        )
    }

    func testFullRootCensusCountsBeyond48SampleAndReconciles() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        for i in 0..<120 { try sandbox.writeFile(name: "doc-\(i).pdf", contents: "pdf-\(i)") }
        for i in 0..<60 { try sandbox.writeFile(name: "shot-\(i).png", contents: "png-\(i)") }
        for i in 0..<10 { try sandbox.writeFile(name: "pack-\(i).zip", contents: "zip-\(i)") }

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, now: Date())
        XCTAssertEqual(census.totalFoundCount, 190)
        XCTAssertEqual(census.sortableCount, 190)
        XCTAssertEqual(census.stayedCount, 0)
        XCTAssertEqual(census.sortableCount + census.stayedCount, census.totalFoundCount)
        XCTAssertEqual(census.proposals.map(\.name), ["Documents", "Images", "Archives"])
        XCTAssertEqual(census.proposals.map(\.count), [120, 60, 10])
        XCTAssertFalse(census.proposals.contains(where: \.isOthers))
        for proposal in census.proposals {
            XCTAssertEqual(proposal.examples.count, 2)
            XCTAssertTrue(proposal.examples.allSatisfy { !$0.isEmpty })
        }
        XCTAssertTrue(census.proposals[0].examples.allSatisfy { $0.hasPrefix("doc-") })
    }

    func testOthersCatchAllOnlyForUnrecognizedFiles() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        for i in 0..<5 { try sandbox.writeFile(name: "paper-\(i).pdf", contents: "pdf-\(i)") }
        try sandbox.writeFile(name: "mystery-one.xyzzy", contents: "unknown")
        try sandbox.writeFile(name: "mystery-two.xyzzy", contents: "unknown")
        try sandbox.writeFile(name: "opaque-no-extension", contents: "unknown")

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, now: Date())
        XCTAssertEqual(census.totalFoundCount, 8)
        XCTAssertEqual(census.sortableCount, 8)
        XCTAssertEqual(census.stayedCount, 0)
        let others = try XCTUnwrap(census.proposals.first(where: \.isOthers))
        XCTAssertEqual(others.name, "Others")
        XCTAssertEqual(others.count, 3)
        XCTAssertEqual(census.proposals.first?.name, "Documents")
        XCTAssertEqual(census.proposals.first?.count, 5)
    }

    func testStayedExclusionsAndExistingFoldersUntouched() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile(name: "keep.pdf", contents: "pdf")
        try sandbox.writeFile(name: ".hidden.pdf", contents: "pdf")
        try sandbox.writeFile(name: "movie-crdownload.crdownload", contents: "partial")
        try sandbox.writeFile(name: "fresh.pdf", contents: "pdf", old: false)
        let target = try sandbox.writeFile(name: "target.pdf", contents: "pdf")
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.downloads.appendingPathComponent("link.pdf").path,
            withDestinationPath: target.path)
        let holen = try sandbox.writeFile(name: "Holen.dmg", contents: "dmg")

        let taxFolder = sandbox.downloads.appendingPathComponent("Tax 2025", isDirectory: true)
        try FileManager.default.createDirectory(at: taxFolder, withIntermediateDirectories: true)
        try Data("inner".utf8).write(to: taxFolder.appendingPathComponent("inner.pdf"))

        let census = try FirstRunCensusBuilder.census(
            in: sandbox.downloads, now: Date(),
            protectedCanonicalPaths: [holen.resolvingSymlinksInPath().path])

        XCTAssertEqual(census.existingFolderCount, 1)
        // Top-level files only: keep.pdf + target.pdf sortable, 5 stayed.
        // The nested file is not counted.
        XCTAssertEqual(census.totalFoundCount, 7)
        XCTAssertEqual(census.sortableCount, 2)
        XCTAssertEqual(census.stayedCount, 5)
        let stayedNames = Set(census.stayedItems.map(\.fileName))
        XCTAssertEqual(stayedNames, [".hidden.pdf", "movie-crdownload.crdownload", "fresh.pdf", "link.pdf", "Holen.dmg"])
        XCTAssertTrue(census.stayedItems.first { $0.fileName == "Holen.dmg" }?.reason.contains("Holen") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: taxFolder.appendingPathComponent("inner.pdf").path))
    }

    func testExistingFolderIsReusedAsProposalName() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        let documents = sandbox.downloads.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try sandbox.writeFile(name: "thesis.pdf", contents: "pdf")

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, now: Date())
        let proposal = try XCTUnwrap(census.proposals.first)
        XCTAssertEqual(proposal.name, "Documents")
        XCTAssertTrue(proposal.isExistingFolder)
    }

    func testMediaFilesMergeIntoOneMediaProposalWhenMediaEnabled() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        var config = Layer1Configuration.default
        config.mediaFoldersEnabled = true
        for i in 0..<3 { try sandbox.writeFile(name: "clip-\(i).mp4", contents: "video") }
        for i in 0..<2 { try sandbox.writeFile(name: "song-\(i).mp3", contents: "audio") }

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, configuration: config, now: Date())
        XCTAssertEqual(census.proposals.count, 1)
        let media = try XCTUnwrap(census.proposals.first)
        XCTAssertEqual(media.name, "Media")
        XCTAssertEqual(media.count, 5)
        XCTAssertEqual(Set(media.classifierDestinations), ["Video", "Audio"])
    }

    func testMediaFilesGoToOthersBucketWhenMediaDisabled() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile(name: "clip.mp4", contents: "video")
        try sandbox.writeFile(name: "notes.pdf", contents: "pdf")

        // Media folders off: the clip joins the Others catch-all bucket
        // (unticking Others in the proposal leaves it in Downloads).
        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, now: Date())
        XCTAssertEqual(census.proposals.map(\.name), ["Documents", "Others"])
        XCTAssertEqual(census.stayedCount, 0)
        XCTAssertEqual(census.sortableCount, 2)
        XCTAssertEqual(census.totalFoundCount, census.sortableCount + census.stayedCount)
    }

    func testSmallSubjectFoldersAreProposedNotStranded() async throws {
        // Regression (live report): with the old five-folder proposal cap,
        // single-file subject categories (Invoices, Screenshots) ranked
        // below the big by-type buckets, overflowed, and stayed in
        // Downloads as "Not in the proposed folders".
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        for i in 0..<30 { try sandbox.writeFile(name: "doc-\(i).pdf") }
        for i in 0..<20 { try sandbox.writeFile(name: "img-\(i).png") }
        for i in 0..<10 { try sandbox.writeFile(name: "pack-\(i).zip") }
        try sandbox.writeFile(name: "installer.dmg")
        try sandbox.writeFile(name: "invoice.pdf")
        try sandbox.writeFile(name: "Screenshot 2026-01-01 at 1.1.1 PM.png")
        try sandbox.writeFile(name: "voice-note.opus")
        try sandbox.writeFile(name: "script.py")

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, now: Date())
        XCTAssertEqual(census.stayedCount, 0)
        XCTAssertEqual(census.sortableCount, census.totalFoundCount)
        XCTAssertEqual(census.proposals.first(where: { $0.name == "Invoices" })?.count, 1)
        XCTAssertEqual(census.proposals.first(where: { $0.name == "Screenshots" })?.count, 1)
        XCTAssertFalse(census.stayedItems.contains(where: { $0.fileName == "invoice.pdf" }))
        XCTAssertFalse(census.stayedItems.contains(where: { $0.fileName.contains("Screenshot") }))
    }

    func testOverflowCategoriesTidyIntoOthersProposal() async throws {
        // More named categories than the proposal cap: the overflow
        // category is counted into Others (not stranded), and its
        // classifier destination rides on the Others proposal so the
        // sort can map it there when Others is ticked.
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        var rules: [ClassificationRule] = []
        for i in 1...10 {
            let dest = String(format: "Cat%02d", i)
            rules.append(ClassificationRule(name: dest, destinationFolder: dest, fileExtension: "ext\(i)"))
            try sandbox.writeFile(name: "file-\(i).ext\(i)")
        }
        try sandbox.writeFile(name: "unknown-one.xyzzy")
        var config = Layer1Configuration.default
        config.userRules = rules

        let census = try FirstRunCensusBuilder.census(in: sandbox.downloads, configuration: config, now: Date())
        XCTAssertEqual(census.stayedCount, 0)
        XCTAssertEqual(census.sortableCount, 11)
        XCTAssertEqual(census.proposals.filter { !$0.isOthers }.count, 9)
        let others = try XCTUnwrap(census.proposals.first(where: \.isOthers))
        XCTAssertEqual(others.count, 2)
        XCTAssertTrue(others.classifierDestinations.contains("Cat10"))
    }

    func testInitialSortBatchUndoSurvivesRestartAndChangedFileIsLeftInPlace() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile(name: "alpha.pdf", contents: "alpha")
        try sandbox.writeFile(name: "beta.pdf", contents: "beta")
        try sandbox.writeFile(name: "pic.png", contents: "png-bytes")
        try sandbox.writeFile(name: "mystery.xyzzy", contents: "unknown")

        let planner = makePlanner(for: sandbox)
        try await planner.enableNewArrivals(in: sandbox.downloads)
        let census = try await planner.firstRunCensus(in: sandbox.downloads, now: Date())
        XCTAssertEqual(census.sortableCount, 4)
        XCTAssertEqual(Set(census.proposals.map(\.name)), ["Documents", "Images", "Others"])

        try await planner.confirmFirstRunFolders(
            census: census,
            mappings: ["Documents": "Documents", "Images": "Images"],
            othersFolderName: "Others",
            tickedExistingFolderNames: []
        )
        let plan = await planner.preview(in: sandbox.downloads, useAI: false)
        XCTAssertEqual(plan.includedItems.count, 4)
        XCTAssertEqual(Set(plan.items.map(\.destinationFolderName)), ["Documents", "Images", "Others"])
        let result = await planner.apply(plan, markFirstPreviewComplete: false)
        XCTAssertEqual(result.moved.count, 4)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Documents/alpha.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("Others/mystery.xyzzy").path))

        let journalEntries = try await planner.mover.journal.entries()
        XCTAssertEqual(journalEntries.filter { $0.batchID == plan.id && $0.status == .completed }.count, 4)

        // Change the moved PNG after the sort: batch undo must leave it in place.
        let movedPNG = sandbox.downloads.appendingPathComponent("Images/pic.png")
        try Data("changed-content".utf8).write(to: movedPNG)

        // Restart: a brand-new planner/mover/journal over the same files.
        let restarted = makePlanner(for: sandbox)
        let outcome = await restarted.mover.restoreBatch(batchID: plan.id)
        XCTAssertEqual(outcome.restored.count, 3)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("alpha.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.downloads.appendingPathComponent("mystery.xyzzy").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedPNG.path))
        XCTAssertEqual(try String(contentsOf: movedPNG, encoding: .utf8), "changed-content")
    }

    func testInitialSortReusesTickedExistingFolder() async throws {
        let sandbox = try FirstRunSandbox()
        defer { sandbox.cleanup() }
        let documents = sandbox.downloads.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try sandbox.writeFile(name: "thesis.pdf", contents: "pdf")

        let planner = makePlanner(for: sandbox)
        try await planner.enableNewArrivals(in: sandbox.downloads)
        let census = try await planner.firstRunCensus(in: sandbox.downloads, now: Date())
        XCTAssertTrue(try XCTUnwrap(census.proposals.first).isExistingFolder)

        try await planner.confirmFirstRunFolders(
            census: census, mappings: ["Documents": "Documents"],
            othersFolderName: nil, tickedExistingFolderNames: ["Documents"])
        let plan = await planner.preview(in: sandbox.downloads, useAI: false)
        let result = await planner.apply(
            plan,
            approvedExistingFolders: [documents],
            markFirstPreviewComplete: false
        )
        XCTAssertEqual(result.moved.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: documents.appendingPathComponent("thesis.pdf").path))
    }
}
