import Foundation
import XCTest
@testable import HolenOrganizer

final class DockThemeTests: XCTestCase {
    func testThemeContrastAndTokens() throws {
        XCTAssertEqual(ThemeTokens.bgPage.light, "#FFFFFF")
        XCTAssertEqual(ThemeTokens.bgPage.dark, "#1E1E1E")
        XCTAssertEqual(try XCTUnwrap(WCAGContrast.ratio(between: "#000000", and: "#FFFFFF")), 21, accuracy: 0.001)
        XCTAssertNil(WCAGContrast.parseHex("not a color"))
        for accent in HolenAccentOption.allCases {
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
    // MARK: - Core-feature stress tests (Wave 4.7 hardening)

    private func directoryTile(_ url: URL, _ label: String, arrangement: Int = 2, display: Int = 1, show: Int = 1, guid: Int = 42) -> [String: Any] {
        [
            "GUID": guid,
            "tile-type": "directory-tile",
            "tile-data": [
                "file-label": label,
                "arrangement": arrangement,
                "displayas": display,
                "showas": show,
                "book": Data([7]),
                "file-data": ["_CFURLString": url.absoluteString, "_CFURLStringType": 15],
            ],
        ]
    }

    private func otherTile(_ label: String) -> [String: Any] {
        ["tile-type": "application-tile", "tile-data": ["file-label": label]]
    }

    private func tileData(of tile: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(tile["tile-data"] as? [String: Any])
    }

    private func recentTileCount(in items: [[String: Any]], recent: URL) -> Int {
        let target = recent.absoluteString.hasSuffix("/") ? String(recent.absoluteString.dropLast()) : recent.absoluteString
        return items.filter { tile in
            guard let data = tile["tile-data"] as? [String: Any],
                  let fileData = data["file-data"] as? [String: Any],
                  let raw = fileData["_CFURLString"] as? String else { return false }
            let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            return trimmed == target
        }.count
    }

    /// Simulates what the real Dock does to every directory tile on
    /// save (proven live 18 Dec 2026): adds managed keys, refreshes
    /// dates/bookmark, and renumbers the GUID.
    private func dockMutated(_ tile: [String: Any]) -> [String: Any] {
        var copy = tile
        copy["GUID"] = 12345
        var data = (copy["tile-data"] as? [String: Any]) ?? [:]
        data["file-type"] = 2
        data["is-beta"] = 0
        data["preferreditemsize"] = -1
        data["file-mod-date"] = Date()
        data["parent-mod-date"] = Date()
        data["book"] = Data([9, 9, 9, 9])
        copy["tile-data"] = data
        return copy
    }

    private func writeDockBackup(at url: URL, items: [[String: Any]]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let root: [String: Any] = ["persistent-others": items]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try data.write(to: url)
    }

    private func makeManager(backend: any DockPreferencesBackend, root: URL, downloads: URL, recent: URL, restarts: RestartCounter, folderIconApplier: (@Sendable (URL) -> Void)? = nil) -> DockStackManager {
        DockStackManager(
            backend: backend,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: { restarts.increment() },
            folderIconApplier: folderIconApplier,
            bookmarkBuilder: { _ in Data([1]) }
        )
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DockCoreTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testEnableDisablePreservesManyUnrelatedTilesExactly() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        var original: [[String: Any]] = (0..<40).map { otherTile("App \($0)") }
        original.insert(directoryTile(downloads, "Downloads"), at: 20)
        let spy = DockBackendSpy(items: original)
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        XCTAssertEqual(spy.snapshot().count, 41)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(original as NSArray))
    }

    func testEnableMintsFreshGUIDAndRepairsInheritedGUID() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads", guid: 42)])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        func holenGUID() -> Int64? {
            spy.snapshot().lazy.compactMap { tile -> Int64? in
                guard (tile["tile-data"] as? [String: Any])?["file-label"] as? String == "Holen" else { return nil }
                return (tile["GUID"] as? NSNumber)?.int64Value ?? (tile["GUID"] as? Int64)
            }.first
        }
        // The Dock caches tile icons by GUID: reusing the Downloads
        // tile's GUID left the Holen tile showing the cached Downloads
        // icon forever (proven live 18 Dec 2026), so enable must mint
        // a fresh one.
        let firstGUID = try XCTUnwrap(holenGUID())
        XCTAssertNotEqual(firstGUID, 42)
        let restartsAfterFirst = restarts.current

        // Idempotent: a correct tile is not rewritten again.
        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, restartsAfterFirst)
        XCTAssertEqual(holenGUID(), firstGUID)

        // Simulate an older build's tile that kept the Downloads GUID:
        // the next enable repairs it with a fresh GUID.
        var tampered = spy.snapshot()
        let holenIndex = try XCTUnwrap(tampered.firstIndex { ($0["tile-data"] as? [String: Any])?["file-label"] as? String == "Holen" })
        tampered[holenIndex]["GUID"] = 42
        spy.replaceItems(tampered)
        _ = try await manager.enable()
        let repairedGUID = try XCTUnwrap(holenGUID())
        XCTAssertNotEqual(repairedGUID, 42)
        XCTAssertGreaterThan(restarts.current, restartsAfterFirst)
    }

    func testEnableAndDisableAreIdempotent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertEqual(restarts.current, 1)

        let firstDisable = try await manager.disable()
        XCTAssertEqual(firstDisable, .restoredOriginal)
        let secondDisable = try await manager.disable()
        XCTAssertEqual(secondDisable, .alreadyInactive)
        XCTAssertEqual(restarts.current, 2)
    }

    func testConcurrentEnableDisableCallsStayConsistent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try? await manager.enable() }
            }
            await group.waitForAll()
        }
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertEqual(restarts.current, 1)

        let outcomes = await withTaskGroup(of: DockDisableOutcome?.self, returning: [DockDisableOutcome?].self) { group in
            for _ in 0..<8 {
                group.addTask { try? await manager.disable() }
            }
            return await group.reduce(into: [DockDisableOutcome?]()) { $0.append($1) }
        }
        XCTAssertEqual(outcomes.filter { $0 == .restoredOriginal }.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .alreadyInactive }.count, 7)
        XCTAssertEqual(restarts.current, 2)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
    }

    func testEnableForcesDateAddedArrangementAndFolderDisplayPreservingShow() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads", arrangement: 0, display: 0, show: 0)])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        let data = try tileData(of: XCTUnwrap(spy.snapshot().first))
        XCTAssertEqual(data["arrangement"] as? Int, 2)
        // Folder display forced (was Stack=0): Holen icon stays in front.
        XCTAssertEqual(data["displayas"] as? Int, DockStackManager.folderDisplayValue)
        XCTAssertEqual(data["showas"] as? Int, 0)
    }

    func testReenableAfterUserRemovedSwappedTileRestoresOriginalOnDisable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let original = directoryTile(downloads, "Downloads")
        let spy = DockBackendSpy(items: [original])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        // User removes the swapped stack entirely.
        spy.replaceItems([otherTile("KeepMe")])
        // Re-enabling must remember the original Downloads tile, not lose it.
        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        let restored = spy.snapshot()
        XCTAssertEqual(restored.count, 2)
        XCTAssertTrue(NSDictionary(dictionary: restored[1]).isEqual(to: original))
    }

    func testEnableAdoptsExistingRecentTileWhenStateLostAndRestoresFromBackup() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let downloadsTile = directoryTile(downloads, "Downloads")
        // Distinct GUIDs (as in a real Dock): this tile is the user's
        // own, not a rewritten Downloads tile, so adoption must not
        // rewrite it.
        let spy = DockBackendSpy(items: [directoryTile(recent, "Recent Downloads", guid: 43), otherTile("Other")])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        // A full backup from the lost swap still holds the Downloads tile.
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let backup: [String: Any] = ["persistent-others": [downloadsTile, otherTile("Other")]]
        let backupData = try PropertyListSerialization.data(fromPropertyList: backup, format: .xml, options: 0)
        try backupData.write(to: support.appendingPathComponent("com.apple.dock.backup.plist"))

        _ = try await manager.enable()
        XCTAssertEqual(spy.snapshot().count, 2)
        XCTAssertEqual(restarts.current, 0)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertTrue(NSDictionary(dictionary: spy.snapshot()[0]).isEqual(to: downloadsTile))
    }

    func testCorruptStateFileIsAdoptedWithoutDuplicate() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        let stateURL = root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("dock-swap-state.json")
        try Data("not json".utf8).write(to: stateURL)

        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        // Adoption normalizes our own leftover tile once (fresh GUID so
        // the Dock re-reads the folder icon), but never duplicates it.
        XCTAssertEqual(restarts.current, 2)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
    }

    func testEnableCollapsesDuplicateRecentTiles() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let duplicate = directoryTile(recent, "Recent Downloads")
        let spy = DockBackendSpy(items: [duplicate, otherTile("Other"), duplicate])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        XCTAssertEqual(spy.snapshot().count, 2)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertEqual(spy.snapshot().count, 1)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
    }

    func testHolenFolderIconIsCompleteNeedleOnAmberFolder() throws {
        let image = try XCTUnwrap(DockStackManager.makeHolenFolderIcon())
        XCTAssertEqual(image.size, NSSize(width: 512, height: 512))
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, 1024)
        XCTAssertEqual(cg.height, 1024)
        let data = try XCTUnwrap(cg.dataProvider?.data) as Data
        func pixel(x: Int, yFromTop: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let offset = yFromTop * cg.bytesPerRow + x * 4
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
        }
        // Transparent corner outside the folder silhouette.
        XCTAssertEqual(pixel(x: 10, yFromTop: 10).a, 0)
        // Folder back tab (top-left, design 120,100): warm amber.
        let back = pixel(x: 240, yFromTop: 200)
        XCTAssertEqual(back.a, 255)
        XCTAssertGreaterThan(back.r, 170)
        XCTAssertTrue((80...150).contains(back.g))
        XCTAssertLessThan(back.b, 60)
        // Needle body (design 256,340): pure white, complete mark present.
        let needle = pixel(x: 512, yFromTop: 680)
        XCTAssertEqual(needle.a, 255)
        XCTAssertGreaterThan(needle.r, 245)
        XCTAssertGreaterThan(needle.g, 245)
        XCTAssertGreaterThan(needle.b, 245)
        // Tall center spike must reach design y~210 (row 420): still white there.
        let spike = pixel(x: 512, yFromTop: 440)
        XCTAssertGreaterThan(spike.r, 240)
        XCTAssertGreaterThan(spike.g, 240)
        // File cards peeking above the folder back (design 360,100):
        // drawn cards behind the folder, near-white tops visible.
        let peek = pixel(x: 720, yFromTop: 200)
        XCTAssertEqual(peek.a, 255)
        XCTAssertGreaterThan(peek.r, 230)
        XCTAssertGreaterThan(peek.g, 230)
        XCTAssertGreaterThan(peek.b, 230)
        // Front pocket below-left of the needle (design 110,380): deep amber.
        let pocket = pixel(x: 220, yFromTop: 760)
        XCTAssertEqual(pocket.a, 255)
        XCTAssertTrue((140...210).contains(pocket.r))
        XCTAssertTrue((60...125).contains(pocket.g))
        XCTAssertLessThan(pocket.b, 50)
    }

    func testLatestRecentFilePicksNewestAndSkipsFolderIconFile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = root.appendingPathComponent("older.txt")
        let newest = root.appendingPathComponent("newest.zip")
        let iconFile = root.appendingPathComponent("Icon\r")
        for url in [older, newest, iconFile] { try Data("x".utf8).write(to: url) }
        let fm = FileManager.default
        let now = Date()
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: older.path)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: newest.path)
        // The stamped folder icon file is the newest by date but must be skipped.
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(3600)], ofItemAtPath: iconFile.path)
        XCTAssertEqual(DockStackManager.latestRecentFile(in: root)?.resolvingSymlinksInPath().path, newest.resolvingSymlinksInPath().path)
    }

    func testHolenFolderIconPeeksLatestFileIcon() throws {
        // Solid red stands in for the newest download's real icon.
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 512 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let redCG = try XCTUnwrap(ctx.makeImage())
        let latest = NSImage(cgImage: redCG, size: NSSize(width: 512, height: 512))
        let image = try XCTUnwrap(DockStackManager.makeHolenFolderIcon(latestFileIcon: latest))
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try XCTUnwrap(cg.dataProvider?.data) as Data
        func pixel(x: Int, yFromTop: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let offset = yFromTop * cg.bytesPerRow + x * 4
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
        }
        // Design (400,100): inside the latest file's icon, above the folder back.
        let peek = pixel(x: 800, yFromTop: 200)
        XCTAssertEqual(peek.a, 255)
        XCTAssertGreaterThan(peek.r, 200)
        XCTAssertLessThan(peek.g, 100)
        XCTAssertLessThan(peek.b, 100)
        // The needle in front is unchanged.
        let needle = pixel(x: 512, yFromTop: 680)
        XCTAssertGreaterThan(needle.r, 245)
        XCTAssertGreaterThan(needle.g, 245)
    }

    func testRefreshFolderIconOnlyWhenSwapActive() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let icons = URLRecorder()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter(), folderIconApplier: { icons.record($0) })

        await manager.refreshFolderIcon()
        XCTAssertEqual(icons.recorded.count, 0)

        _ = try await manager.enable()
        XCTAssertEqual(icons.recorded.count, 1)

        await manager.refreshFolderIcon()
        XCTAssertEqual(icons.recorded.map(\.path), [recent.path, recent.path])
    }

    func testEnableWritesHolenLabelAndAppliesFolderIcon() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let restarts = RestartCounter()
        let icons = URLRecorder()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts, folderIconApplier: { icons.record($0) })

        _ = try await manager.enable()
        let data = try tileData(of: XCTUnwrap(spy.snapshot().first))
        XCTAssertEqual(data["file-label"] as? String, DockStackManager.tileLabel)
        // Folder display: the Holen folder icon stays in front of the
        // tile instead of the newest file's icon (source tile was a
        // Stack, displayas 0, by default).
        XCTAssertEqual(data["displayas"] as? Int, DockStackManager.folderDisplayValue)
        XCTAssertEqual(icons.recorded.map(\.path), [recent.path])

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
    }

    func testEnableMigratesLegacyRecentDownloadsLabelOnActiveSwap() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let original = directoryTile(downloads, "Downloads")
        let spy = DockBackendSpy(items: [original])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 1)

        // Simulate a tile + state written by an older build, when the
        // swapped in tile was still named "Recent Downloads".
        var legacyItems = spy.snapshot()
        var legacyData = try tileData(of: legacyItems[0])
        legacyData["file-label"] = "Recent Downloads"
        legacyItems[0]["tile-data"] = legacyData
        spy.replaceItems(legacyItems)
        let stateURL = root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("dock-swap-state.json")
        let currentState = await manager.currentState()
        var state = try XCTUnwrap(currentState)
        var swappedTile = try XCTUnwrap(try PropertyListSerialization.propertyList(from: XCTUnwrap(state.swappedEntryPlistData), format: nil) as? [String: Any])
        var swappedData = try tileData(of: swappedTile)
        swappedData["file-label"] = "Recent Downloads"
        swappedTile["tile-data"] = swappedData
        state.swappedEntryPlistData = try PropertyListSerialization.data(fromPropertyList: swappedTile, format: .binary, options: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 2) // exactly one migration restart
        let migrated = try tileData(of: XCTUnwrap(spy.snapshot().first))
        XCTAssertEqual(migrated["file-label"] as? String, DockStackManager.tileLabel)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap(spy.snapshot().first)) == NSDictionary(dictionary: original))
    }

    func testEnableAdoptsLegacyNamedTileWithoutRenamingWhenStateLost() async throws {
        // A "Recent Downloads" stack with no Holen state is the user's
        // own tile: adoption must not rename it.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(recent, "Recent Downloads")])
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 0)
        let adopted = try tileData(of: XCTUnwrap(spy.snapshot().first))
        XCTAssertEqual(adopted["file-label"] as? String, "Recent Downloads")

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertTrue(spy.snapshot().isEmpty)
    }

    func testEnableThrowsWhenRecentAndDownloadsBothExistWithoutState() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let items = [directoryTile(downloads, "Downloads"), directoryTile(recent, "Recent Downloads")]
        let spy = DockBackendSpy(items: items)
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        do {
            _ = try await manager.enable()
            XCTFail("enable should refuse to disturb a user's own Recent tile")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .recentTileAlreadyExists)
        }
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(items as NSArray))
        let state = await manager.currentState()
        XCTAssertNil(state)
        XCTAssertEqual(restarts.current, 0)
    }

    func testUserRecreatedDownloadsStackIsPreservedOnDisable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        let userDownloads = directoryTile(downloads, "Downloads", guid: 99)
        spy.replaceItems(spy.snapshot() + [userDownloads])

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertEqual(spy.snapshot().count, 1)
        XCTAssertTrue(NSDictionary(dictionary: spy.snapshot()[0]).isEqual(to: userDownloads))
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
    }

    func testDisableIgnoresDockManagedDateAndBookmarkChanges() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        var items = spy.snapshot()
        var data = try tileData(of: items[0])
        data["parent-mod-date"] = 1_700_000_000
        data["file-mod-date"] = 1_700_000_100
        data["book"] = Data([9, 9, 9])
        var fileData = try XCTUnwrap(data["file-data"] as? [String: Any])
        if let raw = fileData["_CFURLString"] as? String, raw.hasSuffix("/") {
            fileData["_CFURLString"] = String(raw.dropLast())
        }
        data["file-data"] = fileData
        items[0]["tile-data"] = data
        spy.replaceItems(items)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
    }

    func testDisableLeavesTileWhenLabelChanged() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        var items = spy.snapshot()
        var data = try tileData(of: items[0])
        data["file-label"] = "My stuff"
        items[0]["tile-data"] = data
        spy.replaceItems(items)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .leftUntouchedUserModified)
        var dataAfter = try tileData(of: spy.snapshot()[0])
        XCTAssertEqual(dataAfter["file-label"] as? String, "My stuff")
        dataAfter = data
        XCTAssertEqual(dataAfter["file-label"] as? String, "My stuff")
    }

    func testEnableWriteFailureRollsBackStateAndItems() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let items = [directoryTile(downloads, "Downloads")]
        let spy = DockBackendSpy(items: items)
        spy.failWrites = true
        let restarts = RestartCounter()
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: restarts)

        do {
            _ = try await manager.enable()
            XCTFail("enable should surface the write failure")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .invalidDockPreferences)
        }
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(items as NSArray))
        let state = await manager.currentState()
        XCTAssertNil(state)
        XCTAssertEqual(restarts.current, 0)

        spy.failWrites = false
        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
    }

    func testDisableWriteFailureKeepsStateActiveForRetry() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        spy.failWrites = true
        do {
            _ = try await manager.disable()
            XCTFail("disable should surface the write failure")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .invalidDockPreferences)
        }
        let state = await manager.currentState()
        XCTAssertEqual(state?.isActive, true)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)

        spy.failWrites = false
        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
    }

    func testMalformedPersistentOthersThrowsWithoutMutating() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let plistURL = root.appendingPathComponent("dock-test.plist")
        let rootPlist: [String: Any] = ["persistent-others": "oops"]
        let data = try PropertyListSerialization.data(fromPropertyList: rootPlist, format: .xml, options: 0)
        try data.write(to: plistURL)
        let backend = PlistFileDockBackend(plistURL: plistURL)
        let manager = makeManager(backend: backend, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        do {
            _ = try await manager.enable()
            XCTFail("enable should reject malformed preferences")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .invalidDockPreferences)
        }
        XCTAssertEqual(try Data(contentsOf: plistURL), data)
        let state = await manager.currentState()
        XCTAssertNil(state)
    }

    func testEnableWithNoDownloadsTileAddsGUIDAndRemovesCleanly() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [otherTile("One"), otherTile("Two")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        XCTAssertEqual(spy.snapshot().count, 3)
        let added = spy.snapshot()[2]
        XCTAssertNotNil(added["GUID"])
        let data = try tileData(of: added)
        XCTAssertEqual(data["arrangement"] as? Int, 2)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertEqual(spy.snapshot().count, 2)
    }

    // MARK: - Uninstall Dock cleanup (live failure, 18 Dec 2026)

    func testPoliteDisableRestoresWhenDockAddsManagedKeysAndRenumbersGUID() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [otherTile("One"), directoryTile(downloads, "Downloads"), otherTile("Two")]
        let spy = DockBackendSpy(items: originalItems)
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        var mutated = spy.snapshot()
        let holenIndex = try XCTUnwrap(mutated.firstIndex { ($0["tile-data"] as? [String: Any])?["file-label"] as? String == "Holen" })
        mutated[holenIndex] = dockMutated(mutated[holenIndex])
        spy.replaceItems(mutated)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(originalItems as NSArray))
    }

    func testDisableForUninstallRestoresOriginalAfterLabelAndStyleDrift() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [otherTile("One"), directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        var mutated = spy.snapshot()
        let holenIndex = try XCTUnwrap(mutated.firstIndex { ($0["tile-data"] as? [String: Any])?["file-label"] as? String == "Holen" })
        var tile = dockMutated(mutated[holenIndex])
        var data = try tileData(of: tile)
        data["file-label"] = "Recent Downloads"
        data["displayas"] = 0
        data["showas"] = 2
        tile["tile-data"] = data
        mutated[holenIndex] = tile
        spy.replaceItems(mutated)

        let outcome = try await manager.disableForUninstall()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 1)
        XCTAssertEqual(spy.snapshot().count, 2)
    }

    func testEnableAfterInactiveSwapDoesNotResurrectRemovedDownloads() async throws {
        // Swap on (Downloads saved) -> swap off (Downloads restored)
        // -> user removes Downloads themselves -> swap on again must
        // add a fresh tile with no original, and uninstall cleanup
        // must remove it without inventing a Downloads tile.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [otherTile("One"), directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        let firstOutcome = try await manager.disable()
        XCTAssertEqual(firstOutcome, .restoredOriginal)
        spy.replaceItems([otherTile("One")])

        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        let outcome = try await manager.disableForUninstall()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 0)
        XCTAssertEqual(spy.snapshot().count, 1)
    }

    func testDisableForUninstallRemovesAddedTileAndAddsNoDownloadsWhenNoneExisted() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [otherTile("One"), otherTile("Two")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)

        let outcome = try await manager.disableForUninstall()
        XCTAssertEqual(outcome, .removedAddedTile)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 0)
        XCTAssertEqual(spy.snapshot().count, 2)
    }

    func testDisableForUninstallWithoutStateRemovesLegacyTileAndRestoresFromBackup() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("Holen", isDirectory: true)
        let legacyRecent = root.appendingPathComponent("Stow", isDirectory: true).appendingPathComponent("Recent Downloads", isDirectory: true)
        let downloadsTile = directoryTile(downloads, "Downloads")
        let other = otherTile("One")
        let legacyTile = directoryTile(legacyRecent, "Holen", guid: 7)
        let spy = DockBackendSpy(items: [other, legacyTile])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())
        // No swap state file: only the full-Dock backup survives.
        try writeDockBackup(at: root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("com.apple.dock.backup.plist"), items: [other, downloadsTile])

        let outcome = try await manager.disableForUninstall()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: legacyRecent), 0)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 1)
        XCTAssertEqual(spy.snapshot().count, 2)
    }

    func testDisableForUninstallRestoresFromBackupWhenStateOriginalMissing() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let spy = DockBackendSpy(items: [directoryTile(downloads, "Downloads")])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())

        _ = try await manager.enable()
        // Simulate a state file that lost its saved original entry;
        // the full backup written at enable time must still restore.
        let loadedState = await manager.currentState()
        var state = try XCTUnwrap(loadedState)
        state.originalEntryPlistData = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("dock-swap-state.json"), options: .atomic)

        let outcome = try await manager.disableForUninstall()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 1)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
    }

    func testEnableAdoptsLegacyPathTileAndRestoresFromLegacyBackup() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("support", isDirectory: true).appendingPathComponent("Holen", isDirectory: true)
        let legacyRecent = root.appendingPathComponent("Stow", isDirectory: true).appendingPathComponent("Recent Downloads", isDirectory: true)
        let other = otherTile("One")
        let downloadsTile = directoryTile(downloads, "Downloads")
        let spy = DockBackendSpy(items: [other, directoryTile(legacyRecent, "Recent Downloads", guid: 7)])
        let manager = makeManager(backend: spy, root: root, downloads: downloads, recent: recent, restarts: RestartCounter())
        try writeDockBackup(at: root.appendingPathComponent("Stow", isDirectory: true).appendingPathComponent("com.apple.dock.backup.plist"), items: [other, downloadsTile])

        _ = try await manager.enable()
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: legacyRecent), 0)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: downloads), 1)
    }

    // MARK: - Post-restart revert race (live QA, 17 Dec 2026)

    func testEnableRewritesAfterPostRestartRevertAndThenSticks() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [directoryTile(downloads, "Downloads"), otherTile("Other")]
        let spy = DockBackendSpy(items: originalItems)
        let restarts = RestartCounter()
        let race = RestartRaceRecorder()
        let manager = DockStackManager(
            backend: spy,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: {
                restarts.increment()
                if restarts.current == 1 {
                    // Outgoing Dock writes its stale tiles back over the
                    // fresh write as it dies (the live QA race).
                    spy.replaceItems(originalItems)
                }
            },
            bookmarkBuilder: { _ in Data([1]) },
            dockProcessID: { race.nextPID() },
            settleAfterRestart: { race.recordSettled($0) },
            maxEnableRestartAttempts: 3
        )

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 2)
        XCTAssertEqual(race.settled().map { $0 ?? -1 }, [1001, 1002])
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertEqual(spy.snapshot().count, 2)
        let otherData = try tileData(of: spy.snapshot()[1])
        XCTAssertEqual(otherData["file-label"] as? String, "Other")

        // Already enabled and intact: a clean no-op, no extra restart.
        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 2)

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(originalItems as NSArray))
        XCTAssertEqual(restarts.current, 3)
    }

    func testEnableRetryPreservesTilesChangedWhileDockRestarted() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [directoryTile(downloads, "Downloads")]
        let spy = DockBackendSpy(items: originalItems)
        let addedWhileRestarting = otherTile("AddedWhileRestarting")
        let restarts = RestartCounter()
        let settles = RestartCounter()
        let manager = DockStackManager(
            backend: spy,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: {
                restarts.increment()
                if restarts.current == 1 { spy.replaceItems(originalItems) }
            },
            bookmarkBuilder: { _ in Data([1]) },
            dockProcessID: { 2000 },
            settleAfterRestart: { _ in
                settles.increment()
                if settles.current == 1 {
                    spy.replaceItems(spy.snapshot() + [addedWhileRestarting])
                }
            },
            maxEnableRestartAttempts: 3
        )

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 2)
        XCTAssertEqual(settles.current, 2)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertEqual(spy.snapshot().count, 2)
        let addedData = try tileData(of: spy.snapshot()[1])
        XCTAssertEqual(addedData["file-label"] as? String, "AddedWhileRestarting")
    }

    func testEnableThrowsAndRollsBackWhenEveryRestartReverts() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [directoryTile(downloads, "Downloads")]
        let spy = DockBackendSpy(items: originalItems)
        let restarts = RestartCounter()
        let reverting = BoolFlag(true)
        let manager = DockStackManager(
            backend: spy,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: {
                restarts.increment()
                if reverting.value { spy.replaceItems(originalItems) }
            },
            bookmarkBuilder: { _ in Data([1]) },
            dockProcessID: { 3000 },
            settleAfterRestart: { _ in },
            maxEnableRestartAttempts: 3
        )

        do {
            _ = try await manager.enable()
            XCTFail("enable should give up after bounded post-restart reverts")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .invalidDockPreferences)
        }
        XCTAssertEqual(restarts.current, 3)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 0)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(originalItems as NSArray))
        let state = await manager.currentState()
        XCTAssertNil(state)

        reverting.value = false
        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 4)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
    }

    // MARK: - Disable post-restart revert race (live QA re-run, 17 Dec 2026)

    func testDisableRewritesAfterPostRestartRevertAndRestoresCleanly() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [directoryTile(downloads, "Downloads"), otherTile("Other")]
        let spy = DockBackendSpy(items: originalItems)
        let restarts = RestartCounter()
        let race = RestartRaceRecorder()
        let enabledSnapshot = SnapshotBox()
        let armRevert = BoolFlag(false)
        let manager = DockStackManager(
            backend: spy,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: {
                restarts.increment()
                if armRevert.value {
                    armRevert.value = false
                    // Outgoing Dock writes its stale (still-enabled)
                    // tiles back over the restore as it dies.
                    spy.replaceItems(enabledSnapshot.get())
                }
            },
            bookmarkBuilder: { _ in Data([1]) },
            dockProcessID: { race.nextPID() },
            settleAfterRestart: { race.recordSettled($0) },
            maxEnableRestartAttempts: 3
        )

        _ = try await manager.enable()
        XCTAssertEqual(restarts.current, 1)
        enabledSnapshot.set(spy.snapshot())
        armRevert.value = true

        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(restarts.current, 3)
        XCTAssertEqual(race.settled().map { $0 ?? -1 }, [1001, 1002, 1003])
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(originalItems as NSArray))
        let state = await manager.currentState()
        XCTAssertEqual(state?.isActive, false)

        let again = try await manager.disable()
        XCTAssertEqual(again, .alreadyInactive)
        XCTAssertEqual(restarts.current, 3)
    }

    func testDisableThrowsAndStaysActiveWhenEveryRestartReverts() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let recent = root.appendingPathComponent("Recent", isDirectory: true)
        let originalItems: [[String: Any]] = [directoryTile(downloads, "Downloads")]
        let spy = DockBackendSpy(items: originalItems)
        let restarts = RestartCounter()
        let enabledSnapshot = SnapshotBox()
        let revertAlways = BoolFlag(false)
        let manager = DockStackManager(
            backend: spy,
            supportDirectory: root.appendingPathComponent("support", isDirectory: true),
            downloadsDirectory: downloads,
            recentDirectory: recent,
            restartDock: {
                restarts.increment()
                if revertAlways.value { spy.replaceItems(enabledSnapshot.get()) }
            },
            bookmarkBuilder: { _ in Data([1]) },
            dockProcessID: { 3000 },
            settleAfterRestart: { _ in },
            maxEnableRestartAttempts: 3
        )

        _ = try await manager.enable()
        enabledSnapshot.set(spy.snapshot())
        revertAlways.value = true

        do {
            _ = try await manager.disable()
            XCTFail("disable should give up after bounded post-restart reverts")
        } catch let error as DockStackError {
            XCTAssertEqual(error, .invalidDockPreferences)
        }
        XCTAssertEqual(restarts.current, 4)
        XCTAssertEqual(recentTileCount(in: spy.snapshot(), recent: recent), 1)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(enabledSnapshot.get() as NSArray))
        let state = await manager.currentState()
        XCTAssertEqual(state?.isActive, true)

        revertAlways.value = false
        let outcome = try await manager.disable()
        XCTAssertEqual(outcome, .restoredOriginal)
        XCTAssertEqual(restarts.current, 5)
        XCTAssertTrue((spy.snapshot() as NSArray).isEqual(originalItems as NSArray))
        let cleared = await manager.currentState()
        XCTAssertEqual(cleared?.isActive, false)
    }
}

private final class DockBackendSpy: DockPreferencesBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String: Any]]
    var failWrites = false

    init(items: [[String: Any]]) {
        self.items = items
    }

    func snapshot() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func replaceItems(_ newItems: [[String: Any]]) {
        lock.lock()
        defer { lock.unlock() }
        items = newItems
    }

    func readPersistentOthers() throws -> [[String: Any]] {
        snapshot()
    }

    func writePersistentOthers(_ newItems: [[String: Any]]) throws {
        lock.lock()
        defer { lock.unlock() }
        if failWrites { throw DockStackError.invalidDockPreferences }
        items = newItems
    }

    func exportFullBackup(to url: URL) throws {
        let root: [String: Any] = ["persistent-others": snapshot()]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

private final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String: Any]] = []

    func set(_ newItems: [[String: Any]]) {
        lock.lock()
        items = newItems
        lock.unlock()
    }

    func get() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class RestartRaceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var pidCounter = 0
    private var settledPIDs: [Int32?] = []

    func nextPID() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        pidCounter += 1
        return Int32(1000 + pidCounter)
    }

    func recordSettled(_ pid: Int32?) {
        lock.lock()
        defer { lock.unlock() }
        settledPIDs.append(pid)
    }

    func settled() -> [Int32?] {
        lock.lock()
        defer { lock.unlock() }
        return settledPIDs
    }
}

private final class BoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool

    init(_ value: Bool) { stored = value }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private final class URLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func record(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    var recorded: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

private final class RestartCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
