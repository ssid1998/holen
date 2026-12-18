import Foundation
import XCTest
@testable import HolenCore

/// Regression: some signed-in cookie sets make YouTube serve yt-dlp a page
/// it cannot parse ("[youtube] …: The page needs to be reloaded.") while the
/// same video probes fine signed-out. The resolver must retry without
/// cookies, then stop sending that exact jar for the page.
final class MediaResolverCookieTests: XCTestCase {
    private final class FakeRunner: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [[String]] = []

        func run(_ arguments: [String]) -> MediaResolver.ProcessResult {
            lock.lock(); calls.append(arguments); lock.unlock()
            if arguments == ["--version"] {
                return MediaResolver.ProcessResult(status: 0, stdout: Data("2026.01.01\n".utf8))
            }
            let json = #"{"title":"Post","formats":[{"format_id":"http-2176","url":"https://x.test/a.mp4","protocol":"https","ext":"mp4","height":720}]}"#
            if arguments.contains("--cookies") {
                return MediaResolver.ProcessResult(
                    status: 1, stderr: "ERROR: [youtube] BACOis9ykTw: The page needs to be reloaded.\n")
            }
            return MediaResolver.ProcessResult(status: 0, stdout: Data(json.utf8))
        }

        var probeCalls: [[String]] { lock.lock(); defer { lock.unlock() }; return calls.filter { $0.contains("-J") } }
    }

    private func makeResolver(runner: FakeRunner, support: URL) -> MediaResolver {
        MediaResolver(
            supportDirectory: support,
            installer: { directory in
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let binary = directory.appendingPathComponent("yt-dlp_macos")
                FileManager.default.createFile(atPath: binary.path, contents: Data())
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            },
            processRunner: { _, arguments, _ in runner.run(arguments) },
            systemBinaryProvider: { nil }
        )
    }

    private func cookie(_ value: String) -> BrowserCookie {
        BrowserCookie(name: "SID", value: value, domain: ".youtube.com", path: "/",
                      secure: true, expirationDate: 1_900_000_000)
    }

    func testCookieProbeFallsBackSignedOutAndRejectsThatJar() async throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenCookieFallback-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: support) }
        let runner = FakeRunner()
        let resolver = makeResolver(runner: runner, support: support)
        let page = URL(string: "https://www.youtube.com/watch?v=BACOis9ykTw")!
        try await resolver.remember(cookies: [cookie("signed-in")], for: page)

        // With cookies the probe fails; the signed-out retry must succeed.
        let catalog = try await resolver.catalog(for: page)
        XCTAssertEqual(catalog.options.first?.id, "http-2176")
        XCTAssertEqual(runner.probeCalls.count, 2)
        XCTAssertTrue(runner.probeCalls[0].contains("--cookies"))
        XCTAssertFalse(runner.probeCalls[1].contains("--cookies"))

        // The rejected jar is not sent again for this page.
        _ = try await resolver.resolve(page: page, optionID: "http-2176", fresh: true)
        XCTAssertEqual(runner.probeCalls.count, 3)
        XCTAssertFalse(runner.probeCalls[2].contains("--cookies"))

        // Changed cookies from the browser are tried with cookies again
        // (and fall back again when they still break extraction).
        try await resolver.remember(cookies: [cookie("rotated")], for: page)
        _ = try await resolver.catalog(for: page)
        XCTAssertEqual(runner.probeCalls.count, 5)
        XCTAssertTrue(runner.probeCalls[3].contains("--cookies"))
        XCTAssertFalse(runner.probeCalls[4].contains("--cookies"))
    }

    func testSignedOutFailureStillReportsExtractionError() async throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenCookieFallback-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: support) }
        let page = URL(string: "https://www.youtube.com/watch?v=BACOis9ykTw")!
        let resolver = MediaResolver(
            supportDirectory: support,
            installer: { directory in
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let binary = directory.appendingPathComponent("yt-dlp_macos")
                FileManager.default.createFile(atPath: binary.path, contents: Data())
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            },
            processRunner: { _, arguments, _ in
                if arguments == ["--version"] {
                    return MediaResolver.ProcessResult(status: 0, stdout: Data("2026.01.01\n".utf8))
                }
                return MediaResolver.ProcessResult(
                    status: 1, stderr: "ERROR: [youtube] BACOis9ykTw: The page needs to be reloaded.\n")
            },
            systemBinaryProvider: { nil }
        )
        try await resolver.remember(cookies: [cookie("signed-in")], for: page)
        do {
            _ = try await resolver.catalog(for: page)
            XCTFail("expected extraction failure")
        } catch let MediaError.extractionFailed(message) {
            XCTAssertTrue(message.contains("The page needs to be reloaded"), message)
        }
    }
}
