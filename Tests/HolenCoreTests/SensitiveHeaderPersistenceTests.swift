import Foundation
import XCTest
@testable import HolenCore

/// downloads.json must never keep credential headers (Cookie/Authorization)
/// after a download completes, while paused/failed downloads keep them so
/// resume/retry works. Spec: DAY2_3_AUDIT_AND_FIX_SPECS_2026-12-16.md §1.4.
@MainActor
final class SensitiveHeaderPersistenceTests: XCTestCase {
    private func tempRoot() -> (root: URL, defaults: UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sensitive-headers-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(root.appendingPathComponent("out").path, forKey: "downloadDirectory")
        return (root, defaults)
    }

    private func persistedDownloads(in root: URL) throws -> [Download] {
        try JSONDecoder().decode([Download].self, from: Data(contentsOf: root.appendingPathComponent("downloads.json")))
    }

    private func waitUntil(_ timeout: TimeInterval = 30, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("condition not met within \(timeout)s")
    }

    private func hasSensitiveHeader(_ headers: [String: String]) -> Bool {
        headers.keys.contains { Part.sensitiveHeaderNames.contains($0.lowercased()) }
    }

    // §1.4 test 1: completed download strips Cookie/cookie/Authorization/
    // Proxy-Authorization from persisted downloads.json, keeps Referer/User-Agent.
    func testCompletedDownloadStripsSensitiveHeadersFromDisk() async throws {
        let server = try RangeServer(size: 200_000)
        defer { server.stop() }
        let (root, defaults) = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let headers = [
            "Cookie": "session=topsecret",
            "cookie": "other=1",
            "Authorization": "Bearer token123",
            "Proxy-Authorization": "Basic abc",
            "Referer": "https://example.com/page",
            "User-Agent": "HolenTest/1.0",
        ]
        let added = manager.add(url: server.url, headers: headers)
        try await waitUntil { manager.downloads.first { $0.id == added.id }?.status == .completed }
        try await waitUntil {
            let persisted = try? self.persistedDownloads(in: root)
            guard let headers = persisted?.first { $0.id == added.id }?.parts.first?.headers else { return false }
            return !self.hasSensitiveHeader(headers)
        }
        let persisted = try XCTUnwrap(try persistedDownloads(in: root).first { $0.id == added.id })
        let persistedHeaders = try XCTUnwrap(persisted.parts.first?.headers)
        XCTAssertFalse(hasSensitiveHeader(persistedHeaders), "credential headers must not persist after completion: \(persistedHeaders.keys)")
        XCTAssertEqual(persistedHeaders["Referer"], "https://example.com/page")
        XCTAssertEqual(persistedHeaders["User-Agent"], "HolenTest/1.0")
        let inMemory = try XCTUnwrap(manager.downloads.first { $0.id == added.id }?.parts.first?.headers)
        XCTAssertFalse(hasSensitiveHeader(inMemory))
    }

    // §1.4 test 2: paused download retains Cookie so resume succeeds byte-exact;
    // failed records also keep headers on load (only completed are scrubbed).
    func testPausedRetainsCookieAndResumesByteExact() async throws {
        let server = try RangeServer(size: 4_000_000, chunkDelay: 0.02)
        defer { server.stop() }
        let (root, defaults) = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        defaults.set(1, forKey: "connectionsPerDownload")
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let added = manager.add(url: server.url, headers: ["Cookie": "session=topsecret", "Referer": "https://example.com/"])
        try await waitUntil { manager.downloads.first { $0.id == added.id }?.status == .downloading }
        manager.pause(added.id)
        let paused = try XCTUnwrap(manager.downloads.first { $0.id == added.id })
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(paused.parts.first?.headers["Cookie"], "session=topsecret", "paused downloads keep Cookie for resume")
        let persistedPaused = try XCTUnwrap(try persistedDownloads(in: root).first { $0.id == added.id })
        XCTAssertEqual(persistedPaused.parts.first?.headers["Cookie"], "session=topsecret")

        manager.resume(added.id)
        try await waitUntil { manager.downloads.first { $0.id == added.id }?.status == .completed }
        let done = try XCTUnwrap(manager.downloads.first { $0.id == added.id })
        XCTAssertEqual(try Data(contentsOf: done.destination), server.payload, "resumed download is byte-exact")
        let persistedDone = try XCTUnwrap(try persistedDownloads(in: root).first { $0.id == added.id })
        XCTAssertFalse(hasSensitiveHeader(persistedDone.parts.first?.headers ?? [:]), "after completion the persisted record is scrubbed")
    }

    func testFailedRecordKeepsHeadersOnLoad() throws {
        let (root, defaults) = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var failed = Download(
            source: .direct(URL(string: "https://example.com/file.bin")!, referrer: nil),
            fileName: "file.bin",
            directory: root,
            parts: [Part(url: URL(string: "https://example.com/file.bin")!, headers: ["Cookie": "session=topsecret"])]
        )
        failed.status = .failed("boom")
        try JSONEncoder().encode([failed]).write(to: root.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let loaded = try XCTUnwrap(manager.downloads.first { $0.id == failed.id })
        XCTAssertEqual(loaded.parts.first?.headers["Cookie"], "session=topsecret", "failed downloads keep Cookie for retry")
        let persisted = try XCTUnwrap(try persistedDownloads(in: root).first { $0.id == failed.id })
        XCTAssertEqual(persisted.parts.first?.headers["Cookie"], "session=topsecret")
    }

    // §1.4 test 3: pre-existing downloads.json with a completed download
    // containing Cookie is scrubbed on DownloadManager init (load).
    func testLegacyCompletedRecordWithCookieIsScrubbedOnLoad() throws {
        let (root, defaults) = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var legacy = Download(
            source: .direct(URL(string: "https://example.com/file.bin")!, referrer: nil),
            fileName: "file.bin",
            directory: root,
            parts: [Part(url: URL(string: "https://example.com/file.bin")!, headers: ["Cookie": "session=topsecret", "Authorization": "Bearer x", "Referer": "https://example.com/"])]
        )
        legacy.status = .completed
        try JSONEncoder().encode([legacy]).write(to: root.appendingPathComponent("downloads.json"))

        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let loaded = try XCTUnwrap(manager.downloads.first { $0.id == legacy.id })
        XCTAssertEqual(loaded.parts.first?.headers, ["Referer": "https://example.com/"], "legacy completed record scrubbed in memory")
        let persisted = try XCTUnwrap(try persistedDownloads(in: root).first { $0.id == legacy.id })
        XCTAssertEqual(persisted.parts.first?.headers, ["Referer": "https://example.com/"], "legacy completed record scrubbed on disk")
    }

    // §1.4 test 4: downloads.json has 0o600 permissions after save().
    // A queued (start: false) record never touches the network.
    func testDownloadsJSONHasOwnerOnlyPermissionsAfterSave() throws {
        let (root, defaults) = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        _ = manager.add(url: URL(string: "https://example.com/file.bin")!, headers: ["Cookie": "session=topsecret"], start: false)
        manager.save()
        let stateFile = root.appendingPathComponent("downloads.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: stateFile.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // Queued records still carry Cookie in the file (needed for resume),
        // which is exactly why the owner-only permissions matter.
        let persisted = try XCTUnwrap(try persistedDownloads(in: root).first)
        XCTAssertEqual(persisted.parts.first?.headers["Cookie"], "session=topsecret")
    }
}
