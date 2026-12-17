import Foundation
import XCTest
@testable import StowOrganizer

final class DockThemeTests: XCTestCase {
    func testThemeContrastAndTokens() throws {
        XCTAssertEqual(ThemeTokens.bgPage.light, "#FFFFFF")
        XCTAssertEqual(ThemeTokens.bgPage.dark, "#1E1E1E")
        XCTAssertEqual(try XCTUnwrap(WCAGContrast.ratio(between: "#000000", and: "#FFFFFF")), 21, accuracy: 0.001)
        XCTAssertNil(WCAGContrast.parseHex("not a color"))
        for accent in StowAccentOption.allCases {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(WCAGContrast.ratio(between: accent.lightHex, and: accent.textOnLightHex)), 4.5)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(WCAGContrast.ratio(between: accent.darkHex, and: accent.textOnDarkHex)), 4.5)
        }
    }

    func testSwapAndSelectiveRestoreInTemporaryPlist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let backend = PlistFileDockBackend(plistURL: root.appendingPathComponent("dock-test.plist"))
        func tile(_ url: URL, _ label: String) -> [String: Any] {
            ["tile-type": "directory-tile", "tile-data": ["file-label": label, "file-data": ["_CFURLString": url.absoluteString, "_CFURLStringType": 15]]]
        }
        let original = tile(downloads, "Downloads")
        try backend.writePersistentOthers([original])
        let manager = DockStackManager(backend: backend, supportDirectory: root.appendingPathComponent("support"), downloadsDirectory: downloads, recentDirectory: recent, restartDock: {}, bookmarkBuilder: { _ in Data([1, 2, 3]) })
        _ = try await manager.enable()
        var entries = try backend.readPersistentOthers()
        entries.append(tile(root.appendingPathComponent("Other"), "Other"))
        try backend.writePersistentOthers(entries)
        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        let restored = try backend.readPersistentOthers()
        XCTAssertEqual(restored.count, 2)
        XCTAssertTrue(NSDictionary(dictionary: restored[0]).isEqual(to: original))
    }

    func testModifiedTileIsLeftUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let backend = PlistFileDockBackend(plistURL: root.appendingPathComponent("dock-test.plist"))
        let manager = DockStackManager(backend: backend, supportDirectory: root.appendingPathComponent("support"), downloadsDirectory: downloads, recentDirectory: root.appendingPathComponent("Recent"), restartDock: {}, bookmarkBuilder: { _ in Data([1]) })
        _ = try await manager.enable()
        var items = try backend.readPersistentOthers()
        var data = try XCTUnwrap(items[0]["tile-data"] as? [String: Any])
        data["showas"] = 3
        items[0]["tile-data"] = data
        try backend.writePersistentOthers(items)
        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .leftUntouchedUserModified)
        XCTAssertTrue(NSDictionary(dictionary: try backend.readPersistentOthers()[0]).isEqual(to: items[0]))
    }

    func testDisableRestoresWhenOnlyBookmarkBytesDiffer() async throws {
        // The Dock may regenerate bookmark bytes on its own; that alone
        // must not make the tile look user-modified.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let backend = PlistFileDockBackend(plistURL: root.appendingPathComponent("dock-test.plist"))
        let manager = DockStackManager(backend: backend, supportDirectory: root.appendingPathComponent("support"), downloadsDirectory: downloads, recentDirectory: root.appendingPathComponent("Recent"), restartDock: {}, bookmarkBuilder: { _ in Data([1]) })
        _ = try await manager.enable()
        var items = try backend.readPersistentOthers()
        var data = try XCTUnwrap(items[0]["tile-data"] as? [String: Any])
        data["book"] = Data([9, 9, 9])
        items[0]["tile-data"] = data
        try backend.writePersistentOthers(items)
        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertTrue(try backend.readPersistentOthers().isEmpty)
    }

    func testTileFoundByBookmarkWhenPathStringRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads")
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let backend = PlistFileDockBackend(plistURL: root.appendingPathComponent("dock-test.plist"))
        // Real bookmark builder: the tile's book resolves to Recent.
        let manager = DockStackManager(backend: backend, supportDirectory: root.appendingPathComponent("support"), downloadsDirectory: downloads, recentDirectory: recent, restartDock: {})
        _ = try await manager.enable()
        var items = try backend.readPersistentOthers()
        var tileData = try XCTUnwrap(items[0]["tile-data"] as? [String: Any])
        var fileData = try XCTUnwrap(tileData["file-data"] as? [String: Any])
        fileData.removeValue(forKey: "_CFURLString")
        tileData["file-data"] = fileData
        items[0]["tile-data"] = tileData
        try backend.writePersistentOthers(items)
        let intact = try await manager.isSwappedTileIntact()
        XCTAssertTrue(intact)
    }
}
