import XCTest
@testable import HolenCore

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
            supportFolderName: "Holen",
            searchExtensionsRoot: searchRoot,
            bundleID: "com.siddhanth.holen"
        )

        // Enumerated URLs may canonicalize the symlinked temp path
        // (/var -> /private/var); compare resolved paths.
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let paths = plan.pathsToRemove.map { resolved($0) }
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Application Support/Holen"))))
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Caches/com.siddhanth.holen"))))
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Services/Open in Holen.workflow"))))
        XCTAssertTrue(paths.contains(resolved(holenCopy)), "Search's Holen copy should be removed")
        XCTAssertFalse(paths.contains(resolved(otherCopy)), "Other extensions must never be removed")
        XCTAssertEqual(paths.last, resolved(appBundle), "App bundle is removed last")
        XCTAssertFalse(paths.contains(resolved(home.appendingPathComponent("Downloads"))))
        XCTAssertEqual(plan.prefsDomain, "com.siddhanth.holen")
    }

    func testPlanIncludesLegacySupportFolders() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        let plan = UninstallPlan.make(
            home: home,
            appBundleURL: nil,
            supportFolderName: "Holen",
            searchExtensionsRoot: searchRoot,
            bundleID: "com.siddhanth.holen",
            legacySupportFolderNames: ["Stow", "Holen"]
        )
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let paths = plan.pathsToRemove.map { resolved($0) }
        XCTAssertTrue(paths.contains(resolved(home.appendingPathComponent("Library/Application Support/Stow"))))
        XCTAssertEqual(paths.filter { $0 == resolved(home.appendingPathComponent("Library/Application Support/Holen")) }.count, 1)
    }

    func testShellScriptDeletesListedPathsAndPrefsDomainOnly() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        let plan = UninstallPlan.make(
            home: home,
            appBundleURL: URL(fileURLWithPath: "/tmp/Holen.app", isDirectory: true),
            supportFolderName: "Holen",
            searchExtensionsRoot: searchRoot,
            bundleID: "com.siddhanth.holen"
        )
        let script = plan.shellScript
        XCTAssertTrue(script.contains("#!/bin/sh"))
        XCTAssertTrue(script.contains("rm -rf --"))
        XCTAssertTrue(script.contains("'\(home.path)/Library/Application Support/Holen'"))
        XCTAssertTrue(script.contains("defaults delete 'com.siddhanth.holen'"))
        XCTAssertTrue(script.contains("killall cfprefsd"))
        XCTAssertFalse(script.contains("'\(home.path)/Downloads'"), "User files must never be deleted")
    }

    func testShellScriptQuotesPathsWithSpacesAndQuotes() {
        let plan = UninstallPlan(
            pathsToRemove: [URL(fileURLWithPath: "/tmp/U ser's Holen.app", isDirectory: true)],
            prefsDomain: "com.siddhanth.holen"
        )
        XCTAssertTrue(plan.shellScript.contains("'/tmp/U ser'\\''s Holen.app'"))
    }

    func testRemoveHolenFromSearchRegistryPreservesOtherExtensions() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        try FileManager.default.createDirectory(at: searchRoot, withIntermediateDirectories: true)
        let registryURL = searchRoot.appendingPathComponent("installed.json")
        let initial: [[String: Any]] = [
            ["id": "other-ext-1", "name": "uBlock Origin Lite", "enabled": true],
            ["id": "kkjpbbkiglbaioiocoocaffebdionlpm", "name": "Holen", "enabled": true],
            ["id": "other-ext-2", "name": "FluentRead", "enabled": true]
        ]
        let initialData = try JSONSerialization.data(withJSONObject: initial)
        try initialData.write(to: registryURL)

        let removed = BundledExtension.removeHolenFromSearchRegistry(
            in: searchRoot,
            removedFolderIDs: ["kkjpbbkiglbaioiocoocaffebdionlpm"]
        )
        XCTAssertEqual(removed, 1)

        let updatedData = try Data(contentsOf: registryURL)
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: updatedData) as? [[String: Any]])
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(updated.compactMap { $0["id"] as? String }, ["other-ext-1", "other-ext-2"])
    }

    func testRemoveHolenFromSearchRegistryNoOpWhenMissingOrMalformed() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
        let searchRoot = home.appendingPathComponent("Library/Application Support/Search/Extensions", isDirectory: true)
        try FileManager.default.createDirectory(at: searchRoot, withIntermediateDirectories: true)

        XCTAssertEqual(BundledExtension.removeHolenFromSearchRegistry(in: searchRoot), 0)

        let registryURL = searchRoot.appendingPathComponent("installed.json")
        try Data("not-json".utf8).write(to: registryURL)
        XCTAssertEqual(BundledExtension.removeHolenFromSearchRegistry(in: searchRoot), 0)
        XCTAssertEqual(try String(contentsOf: registryURL, encoding: .utf8), "not-json")
    }
}
