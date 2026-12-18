import XCTest
import HolenCore

final class BundledExtensionTests: XCTestCase {
    func testRefreshesAssetsEvenWhenManifestIsUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundled = root.appendingPathComponent("Bundled")
        let installed = root.appendingPathComponent("Support/Browser Extension")
        let fm = FileManager.default
        try fm.createDirectory(at: bundled, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try #"{"version":"1.0.0"}"#.write(to: bundled.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let worker = bundled.appendingPathComponent("worker.js")
        try "old".write(to: worker, atomically: true, encoding: .utf8)
        XCTAssertTrue(try BundledExtension.sync(from: bundled, to: installed))
        XCTAssertFalse(try BundledExtension.sync(from: bundled, to: installed))

        try "new".write(to: worker, atomically: true, encoding: .utf8)
        XCTAssertTrue(try BundledExtension.sync(from: bundled, to: installed))
        let installedWorker = installed.appendingPathComponent("worker.js")
        XCTAssertEqual(try String(contentsOf: installedWorker, encoding: .utf8), "new")

        try fm.removeItem(at: bundled.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try BundledExtension.sync(from: bundled, to: installed))
        XCTAssertEqual(try String(contentsOf: installedWorker, encoding: .utf8), "new")
    }

    func testSyncsSearchCopyWithSearchAdaptations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundled = root.appendingPathComponent("Bundled")
        let installed = root.appendingPathComponent("Support/Browser Extension")
        let searchRoot = root.appendingPathComponent("Search/Extensions")
        let holenCopy = searchRoot.appendingPathComponent("kekx")
        let otherCopy = searchRoot.appendingPathComponent("other")
        let fm = FileManager.default
        try fm.createDirectory(at: bundled, withIntermediateDirectories: true)
        try fm.createDirectory(at: holenCopy, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherCopy, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Bundled (repo) extension.
        try #"{"name":"Holen","version":"1.0.0"}"#.write(to: bundled.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "new-worker".write(to: bundled.appendingPathComponent("background.js"), atomically: true, encoding: .utf8)
        try "new-content".write(to: bundled.appendingPathComponent("content.js"), atomically: true, encoding: .utf8)
        try "<head>\n<title>t</title>".write(to: bundled.appendingPathComponent("popup.html"), atomically: true, encoding: .utf8)
        try "popup-js".write(to: bundled.appendingPathComponent("popup.js"), atomically: true, encoding: .utf8)

        // Search's own copy: rewritten manifest (name field intact), shim files, stale code.
        try #"{"name":"Holen","manifest_version":3}"#.write(to: holenCopy.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "shim".write(to: holenCopy.appendingPathComponent("search-shim.js"), atomically: true, encoding: .utf8)
        try #"["nativeMessaging"]"#.write(to: holenCopy.appendingPathComponent(".search-added"), atomically: true, encoding: .utf8)
        try "stale".write(to: holenCopy.appendingPathComponent("background.js"), atomically: true, encoding: .utf8)
        try "stale".write(to: holenCopy.appendingPathComponent("content.js"), atomically: true, encoding: .utf8)
        try #"{"name":"Other"}"#.write(to: otherCopy.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "stale".write(to: otherCopy.appendingPathComponent("background.js"), atomically: true, encoding: .utf8)

        XCTAssertTrue(try BundledExtension.sync(from: bundled, to: installed, searchExtensionsRoot: searchRoot))

        let worker = try String(contentsOf: holenCopy.appendingPathComponent("background.js"), encoding: .utf8)
        XCTAssertTrue(worker.hasPrefix("import \"/search-shim.js\";\nnew-worker"))
        let content = try Data(contentsOf: holenCopy.appendingPathComponent("content.js"))
        XCTAssertEqual(Array(content.prefix(3)), [0xEF, 0xBB, 0xBF])
        XCTAssertEqual(String(decoding: content.dropFirst(3), as: UTF8.self), "new-content")
        let popup = try String(contentsOf: holenCopy.appendingPathComponent("popup.html"), encoding: .utf8)
        XCTAssertTrue(popup.hasPrefix("<head><script src=\"/search-shim.js\"></script>"))
        XCTAssertEqual(try String(contentsOf: holenCopy.appendingPathComponent("popup.js"), encoding: .utf8), "popup-js")
        // Search-owned files are preserved untouched.
        XCTAssertEqual(try String(contentsOf: holenCopy.appendingPathComponent("manifest.json"), encoding: .utf8), #"{"name":"Holen","manifest_version":3}"#)
        XCTAssertEqual(try String(contentsOf: holenCopy.appendingPathComponent("search-shim.js"), encoding: .utf8), "shim")
        XCTAssertEqual(try String(contentsOf: otherCopy.appendingPathComponent("background.js"), encoding: .utf8), "stale")

        // Second sync: stable copy already current, Search copy still checked and now a no-op.
        XCTAssertFalse(try BundledExtension.sync(from: bundled, to: installed, searchExtensionsRoot: searchRoot))
        XCTAssertEqual(try String(contentsOf: holenCopy.appendingPathComponent("background.js"), encoding: .utf8), worker)

        // A stale Search copy is repaired even when the stable copy is already current.
        try "stale-again".write(to: holenCopy.appendingPathComponent("content.js"), atomically: true, encoding: .utf8)
        XCTAssertFalse(try BundledExtension.sync(from: bundled, to: installed, searchExtensionsRoot: searchRoot))
        let repaired = try Data(contentsOf: holenCopy.appendingPathComponent("content.js"))
        XCTAssertEqual(String(decoding: repaired.dropFirst(3), as: UTF8.self), "new-content")
    }

    func testSearchSyncSkipsMissingRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundled = root.appendingPathComponent("Bundled")
        let installed = root.appendingPathComponent("Support/Browser Extension")
        let fm = FileManager.default
        try fm.createDirectory(at: bundled, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try #"{"version":"1.0.0"}"#.write(to: bundled.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let missingRoot = root.appendingPathComponent("NoSuchSearchFolder")
        XCTAssertTrue(try BundledExtension.sync(from: bundled, to: installed, searchExtensionsRoot: missingRoot))
        XCTAssertEqual(BundledExtension.syncSearchCopy(from: bundled, to: missingRoot), 0)
    }
}
