import XCTest
import MDMCore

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
}
