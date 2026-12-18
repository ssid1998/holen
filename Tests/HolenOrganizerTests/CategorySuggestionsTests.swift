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
        XCTAssertEqual(CategorySuggestions.validated(["Docs", "Samples", "Code", "Receipts", "Archives", "Other"]),
                       ["Docs", "Samples", "Code", "Receipts", "Archives"])
    }

    func testRejectsOverlongNameAndCanonicalDuplicates() {
        XCTAssertEqual(CategorySuggestions.validated([String(repeating: "a", count: 201), "Café", "Cafe\u{301}"]), ["Café"])
    }

    func testValidatedRejectsTypeTitlesAndPreservesNonTypeFolders() {
        let input = ["Documents", "documents", " Installers ", "IMAGES", "Compressed", "Video", "Music", "Work", "Samples"]
        XCTAssertEqual(CategorySuggestions.validated(input), ["Work", "Samples"])
        XCTAssertEqual(CategorySuggestions.validated(["Documents", "Compressed", "Installers", "Images", "Video", "Music"]), [])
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
        XCTAssertFalse(SidebarFolders.showsHeader(for: ["Documents", "Compressed", "Installers", "Images"], mediaEnabled: false))
        XCTAssertFalse(SidebarFolders.showsHeader(for: ["Documents", "Compressed", "Installers", "Images", "Video", "Music"], mediaEnabled: true))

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
}
