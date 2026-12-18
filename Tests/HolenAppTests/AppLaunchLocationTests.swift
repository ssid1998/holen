import Foundation
import XCTest
@testable import HolenAppSupport

final class AppLaunchLocationTests: XCTestCase {
    private let home = "/Users/sid"

    func testInstalledLocationsNeedNoRelocation() {
        XCTAssertNil(AppLaunchLocation.relocationReason(bundlePath: "/Applications/Holen.app", homeDirectoryPath: home))
        XCTAssertNil(AppLaunchLocation.relocationReason(bundlePath: "/Users/sid/Applications/Holen.app", homeDirectoryPath: home))
        XCTAssertNil(AppLaunchLocation.relocationReason(bundlePath: "/Users/sid/Documents/GitHub/holen/dist/build-1/Holen.app", homeDirectoryPath: home))
        XCTAssertNil(AppLaunchLocation.relocationReason(bundlePath: "/Users/sid/Downloads2/Holen.app", homeDirectoryPath: home))
        XCTAssertFalse(AppLaunchLocation.needsRelocation(bundlePath: "/Applications/Holen.app", homeDirectoryPath: home))
    }

    func testMountedVolumeNeedsRelocation() {
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: "/Volumes/Holen/Holen.app", homeDirectoryPath: home), .mountedVolume)
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: "/Volumes/Holen-Internal/Holen.app", homeDirectoryPath: home), .mountedVolume)
        XCTAssertTrue(AppLaunchLocation.needsRelocation(bundlePath: "/Volumes/Holen/Holen.app", homeDirectoryPath: home))
    }

    func testAppTranslocationNeedsRelocation() {
        let path = "/private/var/folders/ab/cd/T/AppTranslocation/12345678-1234-1234-1234-1234567890AB/d/Holen.app"
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: path, homeDirectoryPath: home), .appTranslocation)
    }

    func testDownloadsFolderNeedsRelocation() {
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: "/Users/sid/Downloads/Holen.app", homeDirectoryPath: home), .downloadsFolder)
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: "/Users/sid/Downloads/nested/Holen.app/", homeDirectoryPath: home), .downloadsFolder)
    }

    func testTranslocationWinsOverOtherRules() {
        let path = "/Volumes/Holen/AppTranslocation/xyz/d/Holen.app"
        XCTAssertEqual(AppLaunchLocation.relocationReason(bundlePath: path, homeDirectoryPath: home), .appTranslocation)
    }

    // MARK: - AppRelocator (temporary bundles only)

    private func makeBundle(in parent: URL, marker: String) throws -> URL {
        let bundle = parent.appendingPathComponent("Holen.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: contents.appendingPathComponent("marker.txt"))
        return bundle
    }

    private func marker(in bundle: URL) throws -> String {
        try String(contentsOf: bundle.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)
    }

    func testRelocatorCopiesBundleToApplications() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RelocatorTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeBundle(in: root.appendingPathComponent("Volumes/Holen", isDirectory: true), marker: "new")
        let destination = try makeBundleParent(in: root)
        try AppRelocator.moveBundle(at: source, to: destination)
        XCTAssertEqual(try marker(in: destination), "new")
        // Source is copied, not consumed: the DMG copy stays intact.
        XCTAssertEqual(try marker(in: source), "new")
    }

    private func makeBundleParent(in root: URL) throws -> URL {
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        return applications.appendingPathComponent("Holen.app")
    }

    func testRelocatorReplacesExistingInstallCleanly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RelocatorTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeBundle(in: root.appendingPathComponent("Downloads", isDirectory: true), marker: "new")
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let destination = try makeBundle(in: applications, marker: "old")
        try Data("stale".utf8).write(to: destination.appendingPathComponent("Contents/stale.txt"))

        try AppRelocator.moveBundle(at: source, to: destination)
        XCTAssertEqual(try marker(in: destination), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Contents/stale.txt").path))
        // No staging leftovers beside the installed bundle.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: applications.path)
        XCTAssertEqual(siblings, ["Holen.app"])
    }

    func testRelocatorThrowsAndLeavesSourceIntactWhenDestinationUnwritable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RelocatorTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try makeBundle(in: root.appendingPathComponent("Downloads", isDirectory: true), marker: "new")
        // Destination parent is a regular file, so staging must fail.
        let blocker = root.appendingPathComponent("Applications")
        try Data("not a directory".utf8).write(to: blocker)
        XCTAssertThrowsError(try AppRelocator.moveBundle(at: source, to: blocker.appendingPathComponent("Holen.app")))
        XCTAssertEqual(try marker(in: source), "new")
    }

    func testRelocatorSamePathIsNoOp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RelocatorTests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try makeBundle(in: root, marker: "here")
        try AppRelocator.moveBundle(at: bundle, to: bundle)
        XCTAssertEqual(try marker(in: bundle), "here")
    }
}
