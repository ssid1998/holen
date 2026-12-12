import Foundation
import XCTest
@testable import MDMCore

final class ExtensionLoopbackTests: XCTestCase {
    @MainActor
    func testJavaScriptCaptureThroughServerToDisk() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["STOW_RUN_NODE"] == "1" else { throw XCTSkip("Set STOW_RUN_NODE=1 with Node installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StowHandoff-" + UUID().uuidString)
        let downloads = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suite = "stow.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(downloads.path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let auth = BridgeAuthStore(supportDirectory: root)
        let fixture = try RangeServer(size: 65536)
        defer { fixture.stop() }
        let handler = ExtensionAPI.handler(for: manager, authStore: auth, mediaEnabled: { false }) { request in
            guard case .direct(let url, let referrer, let name, let headers, let app, let tag) = request,
                  url == fixture.url else { return XCTFail("Unexpected request") }
            manager.add(url: url, referrer: referrer, fileName: name, headers: headers, directory: downloads, sourceApp: app, tag: tag)
        }
        let server = LocalServer(port: 0, authStore: auth, handler: handler)
        let port = try await server.startAndWait()
        defer { server.stop() }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Extension/test/handoff.test.mjs")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", script.path]
        process.environment = ["PATH": env["PATH"] ?? "", "STOW_TEST_PORT": String(port),
            "STOW_TEST_ORIGIN": "chrome-extension://" + LocalServer.defaultPinnedExtensionID,
            "STOW_TEST_URL": fixture.url.absoluteString, "STOW_BACKGROUND": env["STOW_BACKGROUND"] ?? ""]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: Data(auth.currentPairingCode().utf8))
        try input.fileHandleForWriting.close()
        for _ in 0..<400 {
            if !process.isRunning && manager.downloads.first?.status == .completed { break }
            if !process.isRunning && process.terminationStatus != 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !process.isRunning else { return XCTFail("Node timed out") }
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(manager.downloads.count, 1)
        XCTAssertEqual(manager.downloads.first?.status, .completed)
        XCTAssertEqual(manager.downloads.first?.sourceApp, "Chrome")
        let actual = try Data(contentsOf: downloads.appendingPathComponent("file.bin"))
        XCTAssertEqual(actual, fixture.payload)
    }
}
