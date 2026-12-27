import Foundation
import HolenCore
import XCTest
@testable import HolenOrganizer

final class CategorySuggestionsTests: XCTestCase {
    func testRejectsUnsafeNamesAndDeduplicates() {
        let suggestions = [" ../escape ", ".hidden", "a/b", "a\\b", "a:b", "", "Invoices", " invoices ", "Bad\nName", "Research"]
        XCTAssertEqual(CategorySuggestions.validated(suggestions), ["Invoices", "Research"])
    }

    func testKeepsOnlyFiveValidSuggestions() {
        XCTAssertEqual(CategorySuggestions.validated(["Docs", "Samples", "Code", "Receipts", "Notes", "Misc"]),
                       ["Docs", "Samples", "Code", "Receipts", "Notes"])
    }

    func testRejectsOverlongNameAndCanonicalDuplicates() {
        XCTAssertEqual(CategorySuggestions.validated([String(repeating: "a", count: 201), "Café", "Cafe\u{301}"]), ["Café"])
    }

    func testValidatedRejectsTypeTitlesAndPreservesNonTypeFolders() {
        let input = ["Documents", "documents", " Installers ", "IMAGES", "Archives", "Video", "Music", "Work", "Samples"]
        XCTAssertEqual(CategorySuggestions.validated(input), ["Work", "Samples"])
        XCTAssertEqual(CategorySuggestions.validated(["Documents", "Archives", "Installers", "Images", "Video", "Music"]), [])
        // Onboarding confirmation validates starter-pack names (type titles
        // included) without the five-name suggestion cap.
        XCTAssertEqual(
            CategorySuggestions.validated(["Documents", "Images", "Installers", "Archives", "Invoices", "Research", "Code"], limit: 7, allowTypeTitles: true),
            ["Documents", "Images", "Installers", "Archives", "Invoices", "Research", "Code"]
        )
    }

    func testSidebarFoldersFiltersVisibleTypeTitlesCapAndEmptyHeaderInTempRoot() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CategorySuggestionsTests-\(UUID().uuidString)", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(
            SidebarFolders.filtered(["Documents", "documents", " Installers ", "IMAGES", "Samples", "Work"], mediaEnabled: false),
            ["Samples", "Work"]
        )
        XCTAssertEqual(
            SidebarFolders.filtered(["Documents", "Work", "Samples", "Invoices", "Receipts", "Design", "Projects"], mediaEnabled: false),
            ["Work", "Samples", "Invoices", "Receipts", "Design"]
        )
        XCTAssertEqual(
            SidebarFolders.filtered(["Video", "Music", "Work"], mediaEnabled: false),
            ["Video", "Music", "Work"]
        )
        XCTAssertEqual(
            SidebarFolders.filtered(["Video", "Music", "Work"], mediaEnabled: true),
            ["Work"]
        )
        XCTAssertFalse(SidebarFolders.showsHeader(for: ["Documents", "Archives", "Installers", "Images"], mediaEnabled: false))
        XCTAssertFalse(SidebarFolders.showsHeader(for: ["Documents", "Archives", "Installers", "Images", "Video", "Music"], mediaEnabled: true))

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0, noEvidenceCooldown: 0, stabilityInterval: 0, stabilitySamples: 1
        ))
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let policyURL = support.appendingPathComponent("sort-policy.json")

        let bootstrap = SweepPlanner(
            safetyGate: gate,
            mover: ExclusiveMover(journal: journal, safetyGate: gate),
            metadataStore: SourceMetadataStore(),
            policyStateURL: policyURL
        )
        try await bootstrap.enableNewArrivals(in: downloads)
        let canonicalDownloads = downloads.resolvingSymlinksInPath().path
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: policyURL)) as? [String: Any]
        )
        json["categoryTargets"] = [
            canonicalDownloads: [
                "Documents": "Documents",
                "Images": "Images",
                "Installers": "Installers",
                "Samples": "Samples",
                "Work": "Work"
            ]
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: policyURL)

        let reloaded = SweepPlanner(
            safetyGate: gate,
            mover: ExclusiveMover(journal: journal, safetyGate: gate),
            metadataStore: SourceMetadataStore(),
            policyStateURL: policyURL
        )
        let confirmed = await reloaded.confirmedFolderNames(in: downloads)
        XCTAssertEqual(SidebarFolders.filtered(confirmed, mediaEnabled: false), ["Samples", "Work"])
        XCTAssertTrue(SidebarFolders.showsHeader(for: confirmed, mediaEnabled: false))

        json["categoryTargets"] = [
            canonicalDownloads: [
                "Documents": "Documents",
                "Images": "Images",
                "Installers": "Installers"
            ]
        ]
        try JSONSerialization.data(withJSONObject: json).write(to: policyURL)

        let onlyTypesPlanner = SweepPlanner(
            safetyGate: gate,
            mover: ExclusiveMover(journal: journal, safetyGate: gate),
            metadataStore: SourceMetadataStore(),
            policyStateURL: policyURL
        )
        let onlyTypeFolders = await onlyTypesPlanner.confirmedFolderNames(in: downloads)
        XCTAssertEqual(SidebarFolders.filtered(onlyTypeFolders, mediaEnabled: false), [])
        XCTAssertFalse(SidebarFolders.showsHeader(for: onlyTypeFolders, mediaEnabled: false))
    }

    func testCanonicalArchivesVocabularyAndMergedSidebarCounts() throws {
        XCTAssertEqual(HolenCore.Category.compressed.title, "Archives")
        XCTAssertEqual(HolenCore.Category.other.title, "Others")

        // Fallback when no confirmed folders exist yet
        XCTAssertEqual(
            SidebarFolders.mergedFolders(confirmed: [], mediaEnabled: false),
            ["Documents", "Images", "Archives", "Installers"]
        )
        XCTAssertEqual(
            SidebarFolders.mergedFolders(confirmed: [], mediaEnabled: true),
            ["Documents", "Images", "Archives", "Installers", "Video", "Music"]
        )

        // Confirmed folders drive canonical order and normalize legacy "Compressed" / "Other"
        XCTAssertEqual(
            SidebarFolders.mergedFolders(
                confirmed: ["Other", "Projects", "Compressed", "Screenshots", "Documents", "Archives", "Installers"],
                mediaEnabled: false
            ),
            ["Documents", "Screenshots", "Archives", "Installers", "Others", "Projects"]
        )

        // Deduplicated count: disk files + subfolders + matching downloads counted once
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarCountsTests-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let archives = root.appendingPathComponent("Archives", isDirectory: true)
        let subfolder = docs.appendingPathComponent("Coursebook", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("a".utf8).write(to: docs.appendingPathComponent("report.pdf"))
        try Data("b".utf8).write(to: docs.appendingPathComponent(".DS_Store"))
        try Data("c".utf8).write(to: docs.appendingPathComponent("partial.pdf.part"))
        try Data("d".utf8).write(to: archives.appendingPathComponent("bundle.zip"))

        let dlSorted = Download(
            source: .direct(URL(string: "https://example.com/report.pdf")!, referrer: nil),
            fileName: "report.pdf",
            directory: docs
        )
        let dlPendingAtRoot = Download(
            source: .direct(URL(string: "https://example.com/slides.pdf")!, referrer: nil),
            fileName: "slides.pdf",
            directory: root
        )
        let dlArchiveAtRoot = Download(
            source: .direct(URL(string: "https://example.com/bundle.zip")!, referrer: nil),
            fileName: "bundle.zip",
            directory: root
        )
        let dlInSubfolder = Download(
            source: .direct(URL(string: "https://example.com/chapter1.pdf")!, referrer: nil),
            fileName: "chapter1.pdf",
            directory: subfolder
        )
        let dlOtherAtRoot = Download(
            source: .direct(URL(string: "https://example.com/notes.bin")!, referrer: nil),
            fileName: "notes.bin",
            directory: root
        )

        // Documents: report.pdf (disk + dlSorted deduped = 1) + Coursebook folder (disk + dlInSubfolder deduped = 1) + slides.pdf (root download = 1) = 3
        XCTAssertEqual(
            SidebarFolders.itemCount(forFolder: "Documents", in: root, downloads: [dlSorted, dlPendingAtRoot, dlArchiveAtRoot, dlInSubfolder, dlOtherAtRoot]),
            3
        )
        // Archives: bundle.zip (disk + dlArchiveAtRoot deduped = 1)
        XCTAssertEqual(
            SidebarFolders.itemCount(forFolder: "Archives", in: root, downloads: [dlSorted, dlPendingAtRoot, dlArchiveAtRoot, dlOtherAtRoot]),
            1
        )
        // Legacy "Other" folder matches root `.other` downloads identically to "Others"
        XCTAssertEqual(
            SidebarFolders.itemCount(forFolder: "Other", in: root, downloads: [dlOtherAtRoot]),
            1
        )
        XCTAssertEqual(
            SidebarFolders.itemCount(forFolder: "Others", in: root, downloads: [dlOtherAtRoot]),
            1
        )
    }
}
