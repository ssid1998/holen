import XCTest
@testable import MDMCore

final class UninstallPlanTests: XCTestCase {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("UninstallPlanTests-" + UUID().uuidString, isDirectory: true)
            .appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func writeManifest(in folder: URL, name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"name\":\"\(name)\"}".utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
    }

    func testPlanRemovesOnlyHolenPathsAndSearchCopy() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        let holenCopy = searchRoot.appendingPathComponent("abc-holen-id", isDirectory: true)
        let otherCopy = searchRoot.appendingPathComponent("xyz-other-id", isDirectory: true)
        try writeManifest(in: holenCopy, name: "Holen")
        try writeManifest(in: otherCopy, name: "Other")

        let appBundle = URL(fileURLWithPath: "/tmp/Holen.app", isDirectory: true)
        let plan = UninstallPlan.make(
            home: home,
            appBundleURL: appBundle,
            supportFolderName: "Stow",
            searchExtensionsRoot: searchRoot,
            bundleID: "com.siddhanth.stow"
        )

        // Enumerated URLs may canonicalize the symlinked temp path
        // (/var -> /private/var); compare resolved paths.
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let paths = plan.pathsToRemove.map { resolved($0) }
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Application Support/Stow"))))
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Caches/com.siddhanth.stow"))))
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Services/Open in Holen.workflow"))))
        XCTAssertTrue(paths.contains(resolved(holenCopy)), "Search's Holen copy should be removed")
        XCTAssertFalse(paths.contains(resolved(otherCopy)), "Other extensions must never be removed")
        XCTAssertEqual(paths.last, resolved(appBundle), "App bundle is removed last")
        XCTAssertFalse(paths.contains(resolved(home.appendingPathComponent("Downloads"))))
        XCTAssertEqual(plan.prefsDomain, "com.siddhanth.stow")
    }

    func testShellScriptDeletesListedPathsAndPrefsDomainOnly() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        let plan = UninstallPlan.make(
            home: home,
            appBundleURL: URL(fileURLWithPath: "/tmp/Holen.app", isDirectory: true),
            supportFolderName: "Stow",
            searchExtensionsRoot: searchRoot,
            bundleID: "com.siddhanth.stow"
        )
        let script = plan.shellScript
        XCTAssertTrue(script.contains("#!/bin/sh"))
        XCTAssertTrue(script.contains("rm -rf --"))
        XCTAssertTrue(script.contains("'\(home.path)/Library/Application Support/Stow'"))
        XCTAssertTrue(script.contains("defaults delete 'com.siddhanth.stow'"))
        XCTAssertTrue(script.contains("killall cfprefsd"))
        XCTAssertFalse(script.contains("'\(home.path)/Downloads'"), "User files must never be deleted")
    }

    func testShellScriptQuotesPathsWithSpacesAndQuotes() {
        let plan = UninstallPlan(
            pathsToRemove: [URL(fileURLWithPath: "/tmp/U ser's Holen.app", isDirectory: true)],
            prefsDomain: "com.siddhanth.stow"
        )
        XCTAssertTrue(plan.shellScript.contains("'/tmp/U ser'\\''s Holen.app'"))
    }
}
