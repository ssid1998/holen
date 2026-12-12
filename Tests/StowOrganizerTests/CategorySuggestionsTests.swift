import XCTest
@testable import StowOrganizer

final class CategorySuggestionsTests: XCTestCase {
    func testRejectsUnsafeNamesAndDeduplicates() {
        let suggestions = [" ../escape ", ".hidden", "a/b", "a\\b", "a:b", "", "Invoices", " invoices ", "Bad\nName", "Research"]
        XCTAssertEqual(CategorySuggestions.validated(suggestions), ["Invoices", "Research"])
    }

    func testKeepsOnlyFiveValidSuggestions() {
        XCTAssertEqual(CategorySuggestions.validated(["Docs", "Images", "Code", "Receipts", "Archives", "Other"]),
                       ["Docs", "Images", "Code", "Receipts", "Archives"])
    }

    func testRejectsOverlongNameAndCanonicalDuplicates() {
        XCTAssertEqual(CategorySuggestions.validated([String(repeating: "a", count: 201), "Café", "Cafe\u{301}"]), ["Café"])
    }
}
