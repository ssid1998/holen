import XCTest
@testable import StowOrganizer

final class StowOrganizerSmokeTests: XCTestCase {
    func testModuleLoads() {
        XCTAssertEqual(StowOrganizerVersion.identifier, "com.siddhanth.stow.organizer")
    }
}
