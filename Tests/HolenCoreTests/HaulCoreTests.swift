import AVFoundation
import XCTest
@testable import HolenCore

final class SegmentPlannerTests: XCTestCase {
    func testFreeConnectionTakesIdleSegmentFirst() {
        let segments = [Segment(start: 0, end: 99, received: 10), Segment(start: 100, end: 199, received: 5)]
        XCTAssertEqual(SegmentPlanner.nextAssignment(segments: segments, busy: [0], minimumSplit: 1), .resume(index: 1))
    }

    func testSplitsTheBusySegmentWithMostBytesLeft() {
        var segments = [Segment(start: 0, end: 999, received: 900), Segment(start: 1000, end: 1999, received: 0)]
        let assignment = SegmentPlanner.nextAssignment(segments: segments, busy: [0, 1], minimumSplit: 10)
        XCTAssertEqual(assignment, .split(victim: 1, newSegment: Segment(start: 1500, end: 1999)))
        XCTAssertEqual(SegmentPlanner.apply(assignment!, to: &segments), 2)
        XCTAssertEqual(segments[1].end, 1499)
    }

    func testNoSplitBelowMinimumOrUnknownSize() {
        XCTAssertNil(SegmentPlanner.nextAssignment(segments: [Segment(start: 0, end: 99)], busy: [0], minimumSplit: 100))
        XCTAssertNil(SegmentPlanner.nextAssignment(segments: [Segment(start: 0, end: .max)], busy: [0], minimumSplit: 1))
    }
}

final class TransferTests: XCTestCase {
    private func run(_ server: RangeServer, connections: Int, part: Part? = nil) async throws -> (PartTransfer.Outcome, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outcome = await withCheckedContinuation { continuation in
            PartTransfer(part: part ?? Part(url: server.url), fileURL: file, maxConnections: connections) {
                continuation.resume(returning: $0)
            }.start()
        }
        return (outcome, file)
    }

    func testMultiConnectionDownloadIsByteExact() async throws {
        let server = try RangeServer(size: 6_000_000, chunkDelay: 0.001)
        defer { server.stop() }
        let (outcome, file) = try await run(server, connections: 8)
        guard case .completed(let part) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
        XCTAssertEqual(part.totalBytes, 6_000_000)
        XCTAssertGreaterThan(server.stats.peak, 4, "downloads over several connections at once")
        for range in server.stats.ranges {
            let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int64($0) }
            XCTAssertEqual(bounds.count, 2, "every request has an end: \(range)")
            XCTAssertLessThanOrEqual(bounds[1] - bounds[0] + 1, PartTransfer.requestChunk)
        }
    }

    func testSpeedLimitHoldsDownloadNearTheLimit() async throws {
        let server = try RangeServer(size: 4_000_000, chunkDelay: 0.002)
        defer { server.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let start = Date()
        let outcome = await withCheckedContinuation { continuation in
            let transfer = PartTransfer(part: Part(url: server.url), fileURL: file, maxConnections: 4) { continuation.resume(returning: $0) }
            transfer.setSpeedLimit(2_000_000)
            transfer.start()
        }
        let elapsed = Date().timeIntervalSince(start)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
        XCTAssertGreaterThan(elapsed, 1.6, "4 MB at 2 MB/s takes about 2 s")
        XCTAssertLessThan(elapsed, 3.5)
    }

    func testServerWithoutRangesUsesOneConnection() async throws {
        let server = try RangeServer(size: 2_000_000, supportsRanges: false)
        defer { server.stop() }
        let (outcome, file) = try await run(server, connections: 8)
        guard case .completed(let part) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(part.acceptsRanges)
        XCTAssertEqual(server.stats.peak, 1)
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
    }

    func testStopThenResumeFinishesWithoutRefetching() async throws {
        let server = try RangeServer(size: 4_000_000, chunkDelay: 0.05)
        defer { server.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = PartTransfer(part: Part(url: server.url), fileURL: file, maxConnections: 4) { _ in }
        first.start()
        try await Task.sleep(for: .milliseconds(700))
        let paused = first.stop()
        XCTAssertGreaterThan(paused.receivedBytes, 0)
        XCTAssertLessThan(paused.receivedBytes, 4_000_000)
        let requestsBefore = server.stats.ranges.count

        let outcome = await withCheckedContinuation { continuation in
            PartTransfer(part: paused, fileURL: file, maxConnections: 4) { continuation.resume(returning: $0) }.start()
        }
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
        XCTAssertTrue(server.acceptEncodingsSnapshot.allSatisfy { $0 == "identity" }, "never asks for compressed ranges")
        let resumedRanges = server.stats.ranges.dropFirst(requestsBefore)
        XCTAssertFalse(resumedRanges.contains { $0.hasPrefix("bytes=0-") }, "resume continues from saved offsets")
    }
}

@MainActor
final class DownloadManagerTests: XCTestCase {
    func testAddedDownloadLandsInFolderAndSurvivesRestart() async throws {
        let server = try RangeServer(size: 3_000_000)
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(root.appendingPathComponent("out").path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let added = manager.add(url: server.url)
        manager.add(url: server.url)
        for _ in 0..<200 where manager.downloads.contains(where: { $0.status != .completed }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let names = Set(manager.downloads.map(\.fileName))
        XCTAssertEqual(names, ["file.bin", "file (2).bin"], "second copy gets a unique name")
        let saved = manager.downloads.first { $0.id == added.id }!
        XCTAssertEqual(try Data(contentsOf: saved.destination), server.payload)

        let reloaded = DownloadManager(supportDirectory: root, defaults: defaults)
        XCTAssertEqual(reloaded.downloads.map(\.status), [.completed, .completed])
    }
}

@MainActor
final class ServerFileNameTests: XCTestCase {
    func testContentDispositionReplacesBrowserPlaceholderName() async throws {
        let server = try RangeServer(size: 1000, contentDisposition: "attachment; filename=\"Hello-World-master.zip\"")
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(root.path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: root, defaults: defaults)
        let added = manager.add(url: server.url, fileName: "0b5ba5cb-5d79-46fc-bc77-aa164666b982")
        for _ in 0..<100 where manager.downloads.first?.status != .completed {
            try await Task.sleep(for: .milliseconds(50))
        }
        let download = try XCTUnwrap(manager.downloads.first { $0.id == added.id })
        XCTAssertEqual(download.status, .completed)
        XCTAssertEqual(download.fileName, "Hello-World-master.zip")
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.destination.path))
    }
}

final class MediaCatalogTests: XCTestCase {
    private func catalog(ffmpeg: Bool) throws -> MediaCatalog {
        let url = Bundle.module.url(forResource: "youtube", withExtension: "json", subdirectory: "Fixtures")!
        return MediaCatalog(info: try JSONDecoder().decode(MediaInfo.self, from: Data(contentsOf: url)), canTranscodeContainers: ffmpeg)
    }

    func testWithoutFFmpegOffersOnlyMP4Streams() throws {
        let options = try catalog(ffmpeg: false).options
        XCTAssertEqual(options.first?.label, "MP4 1080p60")
        XCTAssertEqual(options.first?.id, "299+140")
        XCTAssertEqual(options.last?.label, "M4A audio")
        XCTAssertFalse(options.contains { $0.label.contains("4K") })
    }

    func testWithFFmpegOffers4K() throws {
        let options = try catalog(ffmpeg: true).options
        XCTAssertTrue(options.first!.label.hasPrefix("MP4 4K"), options.first!.label)
        XCTAssertEqual(Set(options.map(\.label)).count, options.count, "one option per quality")
    }

    func testStreamOnlyPageOffersYtDlpOptions() throws {
        let url = Bundle.module.url(forResource: "hls-only", withExtension: "json", subdirectory: "Fixtures")!
        let catalog = MediaCatalog(info: try JSONDecoder().decode(MediaInfo.self, from: Data(contentsOf: url)), canTranscodeContainers: false)
        let options = catalog.options
        XCTAssertEqual(options.map(\.label), ["MP4 1080p", "MP4 720p", "MP4 480p", "MP4 288p", "MP4 184p"])
        XCTAssertEqual(options.first?.id, "yt:1080")
        XCTAssertTrue(options.first!.detail.hasPrefix("~"), "size estimated from bitrate × duration: \(options.first!.detail)")
        let resolved = try XCTUnwrap(catalog.resolve(optionID: "yt:720"))
        XCTAssertEqual(resolved.streamFormat, "720")
        XCTAssertTrue(resolved.parts.isEmpty)
        XCTAssertNil(catalog.resolve(optionID: "yt:999"))
    }

    func testDRMFormatsAreNeverOffered() throws {
        let json = #"{"title":"Locked","formats":[{"format_id":"hls-794","url":"https://x.test/a.m3u8","protocol":"m3u8_native","height":360,"vcodec":"avc1","acodec":"mp4a","has_drm":true},{"format_id":"http-360","url":"https://x.test/a.mp4","protocol":"https","ext":"mp4","height":360,"has_drm":false}]}"#
        let catalog = MediaCatalog(info: try JSONDecoder().decode(MediaInfo.self, from: Data(json.utf8)), canTranscodeContainers: true)
        XCTAssertEqual(catalog.options.map(\.id), ["http-360"])
    }

    func testHTTPFormatsWinOverStreamsAtTheSameHeight() throws {
        let json = #"{"title":"Post","formats":[{"format_id":"hls-2176","url":"https://x.test/a.m3u8","protocol":"m3u8_native","ext":"mp4","height":720,"vcodec":"avc1","acodec":"mp4a"},{"format_id":"http-2176","url":"https://x.test/a.mp4","protocol":"https","ext":"mp4","height":720}]}"#
        let catalog = MediaCatalog(info: try JSONDecoder().decode(MediaInfo.self, from: Data(json.utf8)), canTranscodeContainers: false)
        XCTAssertEqual(catalog.options.map(\.id), ["http-2176"])
    }

    func testParsesYtDlpProgressLines() {
        XCTAssertEqual(StreamJob.parseProgress("Holen 1048576 NA 4194304.5 250000.0"), .init(received: 1_048_576, total: 4_194_304, speed: 250_000))
        XCTAssertEqual(StreamJob.parseProgress("Holen 10 20 NA NA"), .init(received: 10, total: 20, speed: 0))
        XCTAssertNil(StreamJob.parseProgress("[download] Destination: x.mp4"))
    }

    func testPlaylistPageUsesFirstVideo() throws {
        let json = #"{"_type":"playlist","title":"Page","entries":[{"title":"Clip","formats":[{"format_id":"0","url":"https://x.test/a.mp4","ext":"mp4"}]},{"title":"Other","formats":[]}]}"#
        let info = try JSONDecoder().decode(MediaInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.title, "Clip")
        XCTAssertEqual(MediaCatalog(info: info, canTranscodeContainers: false).options.map(\.label), ["MP4"])
    }

    func testResolveBuildsOnePartPerStream() throws {
        let resolved = try catalog(ffmpeg: false).resolve(optionID: "299+140")!
        XCTAssertEqual(resolved.fileName, "Big Buck Bunny 60fps 4K - Official Blender Foundation Short Film.mp4")
        XCTAssertEqual(resolved.parts.map(\.formatID), ["299", "140"])
        XCTAssertEqual(resolved.parts[0].headers["User-Agent"], "test")
        XCTAssertNil(try catalog(ffmpeg: false).resolve(optionID: "nope"))
    }
}

final class SecureDNSProxyTests: XCTestCase {
    func testParsesProxyRequestLines() {
        XCTAssertEqual(SecureDNSProxy.target(of: "CONNECT vimeo.com:443 HTTP/1.1"), .init(host: "vimeo.com", port: 443, tunnel: true))
        XCTAssertEqual(SecureDNSProxy.target(of: "CONNECT [2606:4700::6810:84e5]:443 HTTP/1.1"), .init(host: "2606:4700::6810:84e5", port: 443, tunnel: true))
        XCTAssertEqual(SecureDNSProxy.target(of: "GET http://example.com:8080/a?b HTTP/1.1"), .init(host: "example.com", port: 8080, tunnel: false))
        XCTAssertNil(SecureDNSProxy.target(of: "GET /relative HTTP/1.1"))
    }

    func testSecureDNSIsOffByDefault() {
        let suite = "holen.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: SecureDNSProxy.enabledKey))
        XCTAssertNil(SecureDNSProxy(defaults: defaults).activePort)
    }

    func testDownloadsByteExactThroughTheRelay() async throws {
        let suite = "holen.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: SecureDNSProxy.enabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let proxy = SecureDNSProxy(defaults: defaults)
        if proxy.activePort == nil { try proxy.ensureStarted() }
        let server = try RangeServer(size: 5_000_000, chunkDelay: 0.001)
        defer { server.stop() }
        // URLSession never proxies loopback, so reach the test server through the Mac's own network address.
        let address = try XCTUnwrap(Self.lanAddress(), "needs a network interface")
        var components = URLComponents(url: server.url, resolvingAgainstBaseURL: false)!
        components.host = address
        let before = proxy.tunnelsOpened
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outcome = await withCheckedContinuation { continuation in
            PartTransfer(part: Part(url: components.url!), fileURL: file, maxConnections: 8, proxy: proxy) { continuation.resume(returning: $0) }.start()
        }
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
        XCTAssertGreaterThan(proxy.tunnelsOpened - before, 1, "requests went through the relay")
    }
}

extension SecureDNSProxyTests {
    static func lanAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard entry.ifa_addr.pointee.sa_family == UInt8(AF_INET), (Int32(entry.ifa_flags) & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(entry.ifa_addr, socklen_t(entry.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return String(cString: host)
        }
        return nil
    }
}

final class SystemTrustTests: XCTestCase {
    func testExportsTheRootsMacOSTrusts() throws {
        let bundle = SystemTrust.pemBundle()
        let count = bundle.components(separatedBy: "-----BEGIN CERTIFICATE-----").count - 1
        XCTAssertGreaterThan(count, 100, "Apple ships well over 100 root certificates")
        XCTAssertTrue(bundle.hasSuffix("-----END CERTIFICATE-----\n"))
    }
}

final class BrowserCookieTests: XCTestCase {
    func testWritesNetscapeCookieFile() {
        let file = BrowserCookie.netscapeFile([
            BrowserCookie(name: "SID", value: "abc", domain: ".youtube.com", path: "/", secure: true, expirationDate: 1_900_000_000.5),
            BrowserCookie(name: "pref", value: "x", domain: "www.youtube.com", path: "/", secure: false, expirationDate: nil),
        ])
        XCTAssertEqual(file, "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t1900000000\tSID\tabc\nwww.youtube.com\tFALSE\t/\tFALSE\t0\tpref\tx\n")
    }

    func testYtDlpErrorsReadPlainly() {
        let tls = MediaError.extractionFailed("[generic] x: Unable to download webpage: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: self-signed certificate; please report this issue on https://github.com/yt-dlp/yt-dlp/issues")
        XCTAssertEqual(tls.errorDescription, "This site's security certificate isn't trusted by macOS, so Holen won't download from it")
        let other = MediaError.extractionFailed("[x] 1: Video unavailable; please report this issue on https://github.com/yt-dlp")
        XCTAssertEqual(other.errorDescription, "[x] 1: Video unavailable")
    }

    func testBotCheckGetsAFriendlyMessage() {
        let error = MediaError.extractionFailed("[youtube] abc: Sign in to confirm you’re not a bot. This helps protect our community.")
        XCTAssertEqual(error.errorDescription, "YouTube wants to confirm you're not a bot. Sign in to YouTube in your browser, then try again.")
    }
}

final class ChangedFileTests: XCTestCase {
    func testResumeAcceptsServersWithDifferentETags() async throws {
        // Like a CDN: every response carries a different ETag for the same bytes.
        let server = try RangeServer(size: 4_000_000, chunkDelay: 0.05)
        defer { server.stop() }
        server.etag = "\"edge-1\""
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = PartTransfer(part: Part(url: server.url), fileURL: file, maxConnections: 4) { _ in }
        first.start()
        try await Task.sleep(for: .milliseconds(700))
        let paused = first.stop()
        server.etag = "\"edge-2\""
        let outcome = await withCheckedContinuation { continuation in
            PartTransfer(part: paused, fileURL: file, maxConnections: 4) { continuation.resume(returning: $0) }.start()
        }
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: file), server.payload)
    }

    func testResumeRefusesToSpliceAChangedFile() async throws {
        let server = try RangeServer(size: 4_000_000, chunkDelay: 0.05)
        let changed = try RangeServer(size: 4_100_000)
        defer { server.stop(); changed.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = PartTransfer(part: Part(url: server.url), fileURL: file, maxConnections: 4) { _ in }
        first.start()
        try await Task.sleep(for: .milliseconds(700))
        var paused = first.stop()
        paused.url = changed.url
        let outcome = await withCheckedContinuation { continuation in
            PartTransfer(part: paused, fileURL: file, maxConnections: 4) { continuation.resume(returning: $0) }.start()
        }
        guard case .failed(.changedOnServer, _) = outcome else { return XCTFail("\(outcome)") }
    }
}

final class LocalServerTests: XCTestCase {
    private func request(
        method: String = "GET",
        path: String = "/v1/ping",
        host: String?,
        origin: String? = nil,
        client: String? = "extension"
    ) -> LocalServer.Request {
        var headers: [String: String] = [:]
        headers["host"] = host
        headers["origin"] = origin
        headers[LocalServer.clientHeaderName] = client
        return LocalServer.Request(method: method, path: path, headers: headers, body: Data())
    }

    func testOnlyPinnedExtensionOrCLIOnLoopbackIsTrusted() {
        let port = LocalServer.port
        let pinnedOrigin = "chrome-extension://\(LocalServer.defaultPinnedExtensionID)"
        let searchOrigin = "chrome-extension://olpnlnlpgigifiifhfhncpdnndnpggkj"
        let safariOrigin = "safari-web-extension://A1B2C3D4-E5F6-7890-ABCD-EF1234567890"
        XCTAssertTrue(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: pinnedOrigin)))
        XCTAssertTrue(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)")))
        XCTAssertTrue(LocalServer.isTrusted(request(host: "localhost:\(port)", client: "cli")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "OPTIONS", host: "127.0.0.1:\(port)", origin: pinnedOrigin)), "CORS preflight refused")
        XCTAssertFalse(LocalServer.isTrusted(request(method: "OPTIONS", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: searchOrigin)), "CORS preflight refused on /v1/pair")
        XCTAssertFalse(LocalServer.isTrusted(request(host: "evil.example:\(port)", origin: pinnedOrigin)), "DNS rebinding")
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: "https://evil.example")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: "https://evil.example")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: "http://127.0.0.1:\(port)")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: "file://")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: "null")))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: "chrome-extension://otherextensionid")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: "chrome-extension://otherextensionid")))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: searchOrigin)), "Unpaired extension rejected on /v1/ping")
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/download", host: "127.0.0.1:\(port)", origin: searchOrigin)), "Unpaired extension rejected on /v1/download")
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/media/probe", host: "127.0.0.1:\(port)", origin: searchOrigin)))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/files/annotate", host: "127.0.0.1:\(port)", origin: searchOrigin)))
        XCTAssertTrue(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: searchOrigin)))
        XCTAssertTrue(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "localhost:\(port)", origin: safariOrigin)))
        XCTAssertTrue(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: searchOrigin), pairedOrigins: [searchOrigin]))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", origin: pinnedOrigin, client: "cli")))
        XCTAssertFalse(LocalServer.isTrusted(request(method: "POST", path: "/v1/pair", host: "127.0.0.1:\(port)", origin: searchOrigin, client: "cli")))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:\(port)", client: nil)))
    }

    func testForgetsCookiesAfterSignOut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resolver = MediaResolver(supportDirectory: root)
        let page = URL(string: "https://www.youtube.com/watch?v=x")!
        try await resolver.remember(cookies: [BrowserCookie(name: "SID", value: "a", domain: ".youtube.com", path: "/", secure: true)], for: page)
        let jars = root.appendingPathComponent("Cookies")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: jars.path).count, 1)
        try await resolver.remember(cookies: [], for: page)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: jars.path).count, 0)
    }

    func testVerifyDoesNotReadWholeFileWhenRangeIsIgnored() async throws {
        let server = try RangeServer(size: 2_000_000, supportsRanges: false, chunkDelay: 0.05)
        defer { server.stop() }
        let start = Date()
        let problem = await ExtensionAPI.verify(server.url, headers: [:], browserMime: nil)
        XCTAssertNil(problem)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "answers after headers, not after a 3 s body")
    }

    func testCapturedURLMustBeFetchable() async throws {
        let server = try RangeServer(size: 100)
        defer { server.stop() }
        let ok = await ExtensionAPI.verify(server.url, headers: [:], browserMime: "application/zip")
        XCTAssertNil(ok)
        let unreachable = await ExtensionAPI.verify(URL(string: "http://127.0.0.1:1/x")!, headers: [:], browserMime: nil)
        XCTAssertNotNil(unreachable)
    }

    func testParseWaitsForFullBody() {
        let head = "POST /v1/download HTTP/1.1\r\nX-Holen-Client: extension\r\nContent-Length: 4\r\n\r\n"
        XCTAssertNil(LocalServer.parse(Data("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)))
        XCTAssertNil(LocalServer.parse(Data("POST / HTTP/1.1\r\nContent-Length: invalid\r\n\r\n".utf8)))
        XCTAssertNil(LocalServer.parse(Data((head + "ab").utf8)))
        let request = LocalServer.parse(Data((head + "abcd").utf8))
        XCTAssertEqual(request?.headers[LocalServer.clientHeaderName], "extension")
        XCTAssertEqual(request?.body, Data("abcd".utf8))
    }
}

final class MuxerTests: XCTestCase {
    func testAVFoundationMergesVideoAndAudioWithoutFFmpeg() async throws {
        let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try await Muxer.merge(video: fixtures.appendingPathComponent("video.mp4"), audio: fixtures.appendingPathComponent("audio.m4a"),
                              into: output, ffmpeg: nil)
        let asset = AVURLAsset(url: output)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.2)
    }
}

final class MediaSecurityTests: XCTestCase {
    func testMediaToggleIsOffByDefault() {
        let suite = "holen.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(MediaResolver.isEnabled(defaults: defaults))
    }

    func testParsesSHA256FromChecksumsFile() {
        let digest = String(repeating: "a", count: 64)
        let sums = """
        \(String(repeating: "b", count: 64))  yt-dlp
        \(digest.uppercased()) *yt-dlp_macos.zip
        """
        XCTAssertEqual(MediaResolver.parseSHA256(for: "yt-dlp_macos.zip", from: sums), digest)
        XCTAssertNil(MediaResolver.parseSHA256(for: "missing.zip", from: sums))
    }

    func testVerifySHA256RejectsTamperedFile() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ytdlp-test-\(UUID().uuidString).zip")
        try Data("hello-holen".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // SHA-256 of "hello-holen"
        let expected = "7a4f7883efdb89c72f4b8c3f41a2b0d8c0f00000000000000000000000000000"
        XCTAssertThrowsError(try MediaResolver.verifySHA256(fileURL: tmp, expectedHex: expected))
    }

    func testPrepareReportsReadySecurityBlockAndFailureHonesty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-prepare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let makeFakeBinary: MediaResolver.BinaryInstaller = { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bin = directory.appendingPathComponent("yt-dlp_macos")
            try Data("#!/bin/sh\necho 2026.12.12\n".utf8).write(to: bin)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        }

        // 1. Not set up initially before any install (when no system yt-dlp is present)
        let unconfigured = MediaResolver(
            supportDirectory: root.appendingPathComponent("empty"),
            systemBinaryProvider: { nil }
        )
        let initialStatus = await unconfigured.verifyInstalledBinary()
        XCTAssertEqual(initialStatus, .notSetUp)

        // 2. Ready when install & version verification succeed
        let readyResolver = MediaResolver(
            supportDirectory: root.appendingPathComponent("ready"),
            installer: makeFakeBinary,
            processRunner: { _, _, _ in
                MediaResolver.ProcessResult(status: 0, stdout: Data("2026.12.12\n".utf8))
            },
            systemBinaryProvider: { nil }
        )
        let readyStatus = await readyResolver.prepare()
        XCTAssertEqual(readyStatus, .ready(version: "2026.12.12"))
        XCTAssertTrue(readyStatus.isReady)

        // 3. Gatekeeper / system security block (SIGKILL or binary moved to Bin)
        let blockedResolver = MediaResolver(
            supportDirectory: root.appendingPathComponent("blocked"),
            installer: makeFakeBinary,
            processRunner: { executable, _, _ in
                try? FileManager.default.removeItem(at: executable)
                return MediaResolver.ProcessResult(status: 9, terminationReason: .uncaughtSignal)
            },
            systemBinaryProvider: { nil }
        )
        let blockedStatus = await blockedResolver.prepare()
        XCTAssertEqual(blockedStatus, .blockedBySystemSecurity)
        XCTAssertFalse(blockedStatus.isReady)
        XCTAssertEqual(
            blockedStatus.userMessage,
            "macOS couldn’t verify the media helper. Video and audio downloads aren’t available yet."
        )

        // 4. Download or checksum failure reports distinct failure (retryable)
        let failingResolver = MediaResolver(
            supportDirectory: root.appendingPathComponent("failed"),
            installer: { _ in throw MediaError.ytDlpUnavailable("yt-dlp checksum verification failed") },
            processRunner: { _, _, _ in MediaResolver.ProcessResult(status: 0) },
            systemBinaryProvider: { nil }
        )
        let failedStatus = await failingResolver.prepare()
        XCTAssertEqual(failedStatus, .failed("Could not set up yt-dlp: yt-dlp checksum verification failed"))
        XCTAssertFalse(failedStatus.isReady)

        // 5. Privacy & Security prompt guidance covers yt-dlp_macos, Python, and Homebrew advice
        XCTAssertFalse(MediaSecurityPrompt.privacySecuritySettingsURLs.isEmpty)
        XCTAssertTrue(MediaSecurityPrompt.privacySecuritySettingsURLs.allSatisfy { $0.scheme == "x-apple.systempreferences" })
        let keptInstructions = MediaSecurityPrompt.instructions(binaryPresent: true)
        XCTAssertTrue(keptInstructions.contains("Privacy & Security"))
        XCTAssertTrue(keptInstructions.contains("Open Anyway"))
        XCTAssertTrue(keptInstructions.contains("yt-dlp_macos"))
        XCTAssertTrue(keptInstructions.contains("Python"))
        XCTAssertTrue(keptInstructions.contains("brew install yt-dlp"))
        XCTAssertEqual(MediaSecurityPrompt.retryButtonTitle(binaryPresent: true), "Check Again")

        let trashedInstructions = MediaSecurityPrompt.instructions(binaryPresent: false)
        XCTAssertTrue(trashedInstructions.contains("Privacy & Security"))
        XCTAssertTrue(trashedInstructions.contains("Bin"))
        XCTAssertTrue(trashedInstructions.contains("Python"))
        XCTAssertTrue(trashedInstructions.contains("brew install yt-dlp"))
        XCTAssertEqual(MediaSecurityPrompt.retryButtonTitle(binaryPresent: false), "Try Again")
    }

    func testSystemBinaryPreferredWithoutDownloadAndFallsBackWhenBroken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-system-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let systemBinary = root.appendingPathComponent("brew-yt-dlp")
        try Data("#!/bin/sh\necho 2026.03.17\n".utf8).write(to: systemBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: systemBinary.path)

        let sampleInfoJSON = Data(#"{"title":"Clip","formats":[{"format_id":"http-360","url":"https://x.test/a.mp4","protocol":"https","ext":"mp4","height":360}]}"#.utf8)

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var installerCalls = 0
            var ranExecutables: [URL] = []
            func recordInstall() { lock.withLock { installerCalls += 1 } }
            func recordRun(_ url: URL) { lock.withLock { ranExecutables.append(url) } }
        }

        // 1. Verified system binary skips installer download and is used by catalog() and streamJob()
        let okRecorder = Recorder()
        let preferredResolver = MediaResolver(
            supportDirectory: root.appendingPathComponent("preferred"),
            installer: { _ in okRecorder.recordInstall() },
            processRunner: { executable, arguments, _ in
                okRecorder.recordRun(executable)
                if arguments.first == "--version" {
                    return MediaResolver.ProcessResult(status: 0, stdout: Data("2026.03.17\n".utf8))
                }
                return MediaResolver.ProcessResult(status: 0, stdout: sampleInfoJSON)
            },
            systemBinaryProvider: { systemBinary }
        )

        let prepared = await preferredResolver.prepare()
        XCTAssertEqual(prepared, .ready(version: "2026.03.17"))
        XCTAssertEqual(okRecorder.installerCalls, 0)
        let isInstalled = await preferredResolver.isBinaryInstalled
        let hasFallback = await preferredResolver.hasInstalledFallbackBinary
        XCTAssertTrue(isInstalled)
        XCTAssertFalse(hasFallback)

        let pageURL = URL(string: "https://example.com/watch?v=1")!
        let catalog = try await preferredResolver.catalog(for: pageURL)
        XCTAssertEqual(catalog.info.title, "Clip")
        let streamJob = try await preferredResolver.streamJob(
            page: pageURL,
            format: "http-360",
            outputBase: root.appendingPathComponent("out"),
            speedLimit: nil
        ) { _ in }
        XCTAssertEqual(streamJob.executableURL, systemBinary)
        XCTAssertEqual(okRecorder.ranExecutables, [systemBinary, systemBinary])
        XCTAssertEqual(okRecorder.installerCalls, 0)

        // 2. Broken system binary falls back cleanly to downloaded yt-dlp_macos
        let fallbackRecorder = Recorder()
        let fallbackSupport = root.appendingPathComponent("fallback")
        let expectedFallbackBinary = fallbackSupport.appendingPathComponent("bin/yt-dlp/yt-dlp_macos")
        let fallbackResolver = MediaResolver(
            supportDirectory: fallbackSupport,
            installer: { directory in
                fallbackRecorder.recordInstall()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let bin = directory.appendingPathComponent("yt-dlp_macos")
                try Data("#!/bin/sh\necho 2026.12.12\n".utf8).write(to: bin)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
            },
            processRunner: { executable, arguments, _ in
                fallbackRecorder.recordRun(executable)
                if executable == systemBinary {
                    return MediaResolver.ProcessResult(status: 1, stderr: "broken system yt-dlp")
                }
                if arguments.first == "--version" {
                    return MediaResolver.ProcessResult(status: 0, stdout: Data("2026.12.12\n".utf8))
                }
                return MediaResolver.ProcessResult(status: 0, stdout: sampleInfoJSON)
            },
            systemBinaryProvider: { systemBinary }
        )

        let fallbackStatus = await fallbackResolver.prepare()
        XCTAssertEqual(fallbackStatus, .ready(version: "2026.12.12"))
        XCTAssertEqual(fallbackRecorder.installerCalls, 1)

        _ = try await fallbackResolver.catalog(for: pageURL)
        let fallbackJob = try await fallbackResolver.streamJob(
            page: pageURL,
            format: "http-360",
            outputBase: root.appendingPathComponent("out2"),
            speedLimit: nil
        ) { _ in }
        XCTAssertEqual(fallbackJob.executableURL, expectedFallbackBinary)
        XCTAssertTrue(fallbackRecorder.ranExecutables.contains(expectedFallbackBinary))
    }
}

import HolenOrganizer

final class DownloadOrganizerIntegrationTests: XCTestCase {
    @MainActor
    private func makeIsolatedManager(tempRoot: URL) -> (DownloadManager, URL, URL, String) {
        let support = tempRoot.appendingPathComponent("Support")
        let downloads = tempRoot.appendingPathComponent("Downloads")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suiteName = "com.siddhanth.holen.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(downloads.path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: support, defaults: defaults)
        return (manager, support, downloads, suiteName)
    }

    @MainActor
    func testF3F4F5InFlightRegistrationQuarantineMetadataAndDestinationSync() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenCoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (manager, support, downloads, suiteName) = makeIsolatedManager(tempRoot: tempRoot)
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))

        actor EventRecorder {
            var events: [(path: String, active: Bool)] = []
            func record(path: String, active: Bool) {
                events.append((path, active))
            }
            func all() -> [(path: String, active: Bool)] { events }
        }
        let recorder = EventRecorder()

        manager.onInFlightStateChanged = { url, active in
            await recorder.record(path: url.path, active: active)
            if active {
                await gate.registerInFlight(url: url)
                // F3: while registered in-flight during finalize, SafetyGate must defer/wait even on 0-byte placeholder.
                let decision = await gate.evaluateOnce(url: url, in: downloads)
                XCTAssertNotEqual(decision, .skip(.notDirectChild))
            } else {
                await gate.unregisterInFlight(url: url)
            }
        }

        let server = try RangeServer(size: 65_536)
        defer { server.stop() }

        let finishedExpectation = expectation(description: "download finished")
        var finishedDownload: Download?
        manager.onFinished = { download in
            finishedDownload = download
            finishedExpectation.fulfill()
        }

        let added = manager.add(
            url: server.url,
            referrer: "https://example.com/releases",
            fileName: "report.pdf",
            sourceApp: "Chrome",
            tag: "q4-research"
        )
        XCTAssertEqual(added.sourceApp, "Chrome")
        XCTAssertEqual(added.tag, "q4-research")

        await fulfillment(of: [finishedExpectation], timeout: 10.0)
        guard let completed = finishedDownload else {
            return XCTFail("Missing completed download")
        }

        let fileURL = completed.destination
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // F3: In-flight registration toggled true -> false around finalization.
        let events = await recorder.all()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].active, true)
        XCTAssertEqual(events[1].active, false)
        XCTAssertEqual(events[0].path, fileURL.path)

        // F4: Quarantine & kMDItemWhereFroms written on finalized file.
        let quarantineAgent = ExtendedAttributes.quarantineAgentName(at: fileURL)
        XCTAssertEqual(quarantineAgent, "Chrome")
        let whereFroms = ExtendedAttributes.whereFromURLs(at: fileURL)
        XCTAssertEqual(whereFroms, [server.url.absoluteString, "https://example.com/releases"])

        // Also check Info.plist build script sets LSFileQuarantineEnabled.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildScript = try String(contentsOf: repoRoot.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        XCTAssertTrue(buildScript.contains("LSFileQuarantineEnabled"))

        // F5: Move completed download via ExclusiveMover and sync Download.destination back to DownloadManager.
        let journal = UndoJournal(fileURL: support.appendingPathComponent("undo.jsonl"))
        let mover = ExclusiveMover(journal: journal, safetyGate: gate)
        let docsDir = downloads.appendingPathComponent("Documents")
        let outcome = try await mover.move(
            sourceURL: fileURL,
            toDirectory: docsDir,
            reason: "Extension .pdf",
            sourceApp: completed.sourceApp,
            tag: completed.tag
        )
        guard case .moved(let moveResult) = outcome else {
            return XCTFail("Expected .moved outcome, got \(outcome)")
        }

        let synced = manager.syncMovedDownload(from: moveResult.sourceURL, to: moveResult.destinationURL)
        XCTAssertTrue(synced)
        let updatedDownload = manager.downloads.first { $0.id == completed.id }
        XCTAssertEqual(updatedDownload?.destination.path, moveResult.destinationURL.path)
        XCTAssertEqual(updatedDownload?.directory.path, docsDir.path)
        XCTAssertEqual(updatedDownload?.fileName, moveResult.destinationURL.lastPathComponent)

        // Verify persisted downloads.json reflects the updated destination.
        let reloadedManager = DownloadManager(supportDirectory: support, defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reloadedManager.downloads.first { $0.id == completed.id }?.destination.path, moveResult.destinationURL.path)
    }

    func testF3SafetyGateBlocks0BytePlaceholderWhileInFlight() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenF3Gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let gate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let placeholder = tempRoot.appendingPathComponent("archive.zip")
        await gate.registerInFlight(url: placeholder)
        FileManager.default.createFile(atPath: placeholder.path, contents: nil)

        // Both ScopeFilter (0-byte) and G3 (engineInFlight) ensure placeholder is never ready.
        let decision0 = await gate.evaluateOnce(url: placeholder, in: tempRoot)
        XCTAssertEqual(decision0, .skip(.emptyFile))

        // Even if bytes exist before unregistering, G3 engineInFlight still holds it.
        try Data("partial-bytes".utf8).write(to: placeholder)
        let decisionInFlight = await gate.evaluateOnce(url: placeholder, in: tempRoot)
        XCTAssertEqual(decisionInFlight, .wait(.engineInFlight))

        await gate.unregisterInFlight(url: placeholder)
        let decisionReady = await gate.evaluateOnce(url: placeholder, in: tempRoot)
        guard case .ready = decisionReady else {
            return XCTFail("Expected .ready after unregistering in-flight, got \(decisionReady)")
        }
    }
}

final class S3BridgeAndCLIIntegrationTests: XCTestCase {
    @MainActor
    private func makeFixture() async throws -> (
        tempRoot: URL,
        downloads: URL,
        support: URL,
        manager: DownloadManager,
        authStore: BridgeAuthStore,
        safetyGate: SafetyGate,
        metadataStore: SourceMetadataStore,
        server: LocalServer,
        port: UInt16,
        suiteName: String
    ) {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenS3Bridge-\(UUID().uuidString)")
        let downloads = tempRoot.appendingPathComponent("Downloads")
        let support = tempRoot.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let suiteName = "com.siddhanth.holen.s3tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(downloads.path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: support, defaults: defaults)
        let authStore = BridgeAuthStore(supportDirectory: support)
        let safetyGate = SafetyGate(configuration: SafetyGateConfiguration(
            knownDownloadCooldown: 0,
            noEvidenceCooldown: 0,
            stabilityInterval: 0,
            stabilitySamples: 1
        ))
        let metadataStore = SourceMetadataStore(storageURL: support.appendingPathComponent("source-metadata.json"))

        let handler = ExtensionAPI.handler(
            for: manager,
            authStore: authStore,
            watchedRoots: { [downloads] },
            mediaEnabled: { false },
            onAnnotate: { req in
                await metadataStore.annotate(
                    url: req.fileURL,
                    sourceApp: req.sourceApp,
                    sourceURLs: req.sourceURL.map { [$0] } ?? [],
                    tag: req.tag
                )
                if req.sourceURL != nil {
                    await safetyGate.markDownloadEvidence(for: req.fileURL)
                }
            },
            onHold: { fileURL, seconds in
                await safetyGate.hold(url: fileURL, duration: seconds)
            },
            onRequest: { incoming in
                if case .direct(let url, let referrer, let fileName, let headers, let sourceApp, let tag) = incoming {
                    manager.add(
                        url: url,
                        referrer: referrer,
                        fileName: fileName,
                        headers: headers,
                        directory: downloads,
                        sourceApp: sourceApp,
                        tag: tag,
                        start: false
                    )
                }
            }
        )

        let server = LocalServer(port: 0, authStore: authStore, handler: handler)
        let port = try await server.startAndWait()
        return (tempRoot, downloads, support, manager, authStore, safetyGate, metadataStore, server, port, suiteName)
    }

    private func sendHTTP(
        method: String,
        port: UInt16,
        path: String,
        headers: [String: String],
        body: Any? = nil
    ) async throws -> (Int, [String: Any]) {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as! HTTPURLResponse).statusCode
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (status, json)
    }

    @MainActor
    func testTokenFile0600OneTimePairingAndUnauthorizedRejections() async throws {
        let f = try await makeFixture()
        defer {
            f.server.stop()
            UserDefaults.standard.removePersistentDomain(forName: f.suiteName)
            try? FileManager.default.removeItem(at: f.tempRoot)
        }

        // Verify api-token exists with 0600 permissions.
        var st = Darwin.stat()
        XCTAssertEqual(stat(f.authStore.apiTokenURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // 1. Unauthenticated / invalid bearer -> 401.
        let (unauthStatus, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "cli"]
        )
        XCTAssertEqual(unauthStatus, 401)

        let (badBearerStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/files/hold",
            headers: ["X-Holen-Client": "cli", "Authorization": "Bearer wrong-token"],
            body: ["path": f.downloads.appendingPathComponent("x.pdf").path, "seconds": 60]
        )
        XCTAssertEqual(badBearerStatus, 401)

        // 2. Unpinned extension origin -> 403.
        let code = f.authStore.currentPairingCode()
        let (badOriginStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": "chrome-extension://unpinnedid"],
            body: ["pairingCode": code]
        )
        XCTAssertEqual(badOriginStatus, 403)

        // 3. Valid one-time pairing from pinned extension origin -> 200; replay -> 403.
        let pinnedOrigin = "chrome-extension://\(LocalServer.defaultPinnedExtensionID)"
        let (pairStatus, pairJSON) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": pinnedOrigin],
            body: ["pairingCode": code]
        )
        XCTAssertEqual(pairStatus, 200)
        let extToken = try XCTUnwrap(pairJSON["token"] as? String)
        XCTAssertEqual(pairJSON["mediaEnabled"] as? Bool, false)
        XCTAssertTrue(f.authStore.isValidBearerToken(extToken, clientType: "extension"))
        XCTAssertFalse(f.authStore.isValidBearerToken(extToken, clientType: "cli"))
        XCTAssertFalse(f.authStore.isValidBearerToken(f.authStore.currentAPIToken(), clientType: "extension"))
        XCTAssertFalse(f.authStore.isValidBearerToken(extToken, clientType: nil))

        let (replayStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": pinnedOrigin],
            body: ["pairingCode": code]
        )
        XCTAssertEqual(replayStatus, 403)

        XCTAssertFalse(f.authStore.hasRecentExtensionPing)
        let (cliPingStatus, _) = try await sendHTTP(
            method: "GET", port: f.port, path: "/v1/ping",
            headers: ["X-Holen-Client": "cli", "Authorization": "Bearer \(f.authStore.currentAPIToken())"]
        )
        XCTAssertEqual(cliPingStatus, 200)
        XCTAssertFalse(f.authStore.hasRecentExtensionPing)

        // 4. Paired token accesses /v1/ping -> 200; media endpoints gated -> 403 when Media is OFF.
        let (pingStatus, pingJSON) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Authorization": "Bearer \(extToken)"]
        )
        XCTAssertEqual(pingStatus, 200)
        XCTAssertTrue(f.authStore.hasRecentExtensionPing)
        XCTAssertEqual(pingJSON["app"] as? String, "Holen")
        XCTAssertEqual(pingJSON["mediaEnabled"] as? Bool, false)

        let (probeStatus, probeJSON) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/media/probe",
            headers: ["X-Holen-Client": "extension", "Authorization": "Bearer \(extToken)"],
            body: ["pageURL": "https://example.com/video"]
        )
        XCTAssertEqual(probeStatus, 403)
        XCTAssertTrue((probeJSON["error"] as? String)?.localizedCaseInsensitiveContains("disabled") ?? false)

        let (mediaDLStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/media/download",
            headers: ["X-Holen-Client": "extension", "Authorization": "Bearer \(extToken)"],
            body: ["pageURL": "https://example.com/video", "optionID": "18"]
        )
        XCTAssertEqual(mediaDLStatus, 403)
    }

    @MainActor
    func testNonPinnedSearchAndSafariExtensionsPairPersistAndBruteForceRotates() async throws {
        let f = try await makeFixture()
        defer {
            f.server.stop()
            UserDefaults.standard.removePersistentDomain(forName: f.suiteName)
            try? FileManager.default.removeItem(at: f.tempRoot)
        }

        let searchOrigin = "chrome-extension://olpnlnlpgigifiifhfhncpdnndnpggkj"
        let safariOriginUpper = "safari-web-extension://A1B2C3D4-E5F6-7890-ABCD-EF1234567890"
        let safariOriginLower = "safari-web-extension://a1b2c3d4-e5f6-7890-abcd-ef1234567890"
        let strayValidOrigin = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

        // 1. Unpaired non-pinned extension origin is rejected on normal routes.
        let (unpairedPing, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin, "Authorization": "Bearer fake"]
        )
        XCTAssertEqual(unpairedPing, 403)

        // 2. Web origins, invalid extension IDs, OPTIONS, and CLI with Origin remain blocked on /v1/pair.
        let initialCode = f.authStore.currentPairingCode()
        for badOrigin in ["https://evil.example", "http://127.0.0.1:\(f.port)", "file://", "null", "chrome-extension://otherextensionid"] {
            let (status, _) = try await sendHTTP(
                method: "POST",
                port: f.port,
                path: "/v1/pair",
                headers: ["X-Holen-Client": "extension", "Origin": badOrigin],
                body: ["pairingCode": initialCode]
            )
            XCTAssertEqual(status, 403, "Expected 403 for origin \(badOrigin)")
        }

        let (optionsStatus, _) = try await sendHTTP(
            method: "OPTIONS",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin]
        )
        XCTAssertEqual(optionsStatus, 403)

        let (cliOriginStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "cli", "Origin": searchOrigin],
            body: ["pairingCode": initialCode]
        )
        XCTAssertEqual(cliOriginStatus, 403)

        // 3. Brute-force guard: 4 wrong attempts keep code; 5th rotates activePairingCode.
        for attempt in 1...4 {
            let (badStatus, _) = try await sendHTTP(
                method: "POST",
                port: f.port,
                path: "/v1/pair",
                headers: ["X-Holen-Client": "extension", "Origin": searchOrigin],
                body: ["pairingCode": "WRONG\(attempt)00"]
            )
            XCTAssertEqual(badStatus, 403)
            XCTAssertEqual(f.authStore.currentPairingCode(), initialCode)
        }
        let (fifthBadStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin],
            body: ["pairingCode": "WRONG500"]
        )
        XCTAssertEqual(fifthBadStatus, 403)
        let rotatedCode = f.authStore.currentPairingCode()
        XCTAssertNotEqual(rotatedCode, initialCode)

        // Old code no longer works after rotation.
        let (staleStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin],
            body: ["pairingCode": initialCode]
        )
        XCTAssertEqual(staleStatus, 403)

        // 4. Search extension pairs with valid code, persists 0600 extension-origins.json, and passes /v1/ping.
        let (searchPairStatus, searchPairJSON) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin],
            body: ["pairingCode": rotatedCode]
        )
        XCTAssertEqual(searchPairStatus, 200)
        let searchToken = try XCTUnwrap(searchPairJSON["token"] as? String)
        XCTAssertTrue(f.authStore.isTrustedExtensionOrigin(searchOrigin))

        var st = Darwin.stat()
        XCTAssertEqual(stat(f.authStore.extensionOriginsURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let (searchPingStatus, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin, "Authorization": "Bearer \(searchToken)"]
        )
        XCTAssertEqual(searchPingStatus, 200)

        // Stray unpaired extension origin is still rejected even with a valid token.
        let (strayPingStatus, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": strayValidOrigin, "Authorization": "Bearer \(searchToken)"]
        )
        XCTAssertEqual(strayPingStatus, 403)

        // 5. Safari Web Extension pairs and normalizes uppercase UUID host.
        let safariCode = f.authStore.currentPairingCode()
        let (safariPairStatus, safariPairJSON) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": safariOriginUpper],
            body: ["pairingCode": safariCode]
        )
        XCTAssertEqual(safariPairStatus, 200)
        let safariToken = try XCTUnwrap(safariPairJSON["token"] as? String)
        XCTAssertTrue(f.authStore.isTrustedExtensionOrigin(safariOriginLower))

        let (safariPingStatus, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": safariOriginLower, "Authorization": "Bearer \(safariToken)"]
        )
        XCTAssertEqual(safariPingStatus, 200)

        // 6. Persistence across BridgeAuthStore reload + new LocalServer instance.
        f.server.stop()
        let reloadedAuth = BridgeAuthStore(supportDirectory: f.support)
        XCTAssertTrue(reloadedAuth.isTrustedExtensionOrigin(searchOrigin))
        XCTAssertTrue(reloadedAuth.isTrustedExtensionOrigin(safariOriginUpper))
        let reloadedHandler = ExtensionAPI.handler(
            for: f.manager,
            authStore: reloadedAuth,
            watchedRoots: { [f.downloads] },
            mediaEnabled: { false },
            onRequest: { _ in }
        )
        let reloadedServer = LocalServer(port: 0, authStore: reloadedAuth, handler: reloadedHandler)
        let reloadedPort = try await reloadedServer.startAndWait()
        defer { reloadedServer.stop() }

        let (persistedSearchPing, _) = try await sendHTTP(
            method: "GET",
            port: reloadedPort,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin, "Authorization": "Bearer \(searchToken)"]
        )
        XCTAssertEqual(persistedSearchPing, 200)

        let (persistedSafariPing, _) = try await sendHTTP(
            method: "GET",
            port: reloadedPort,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": safariOriginUpper, "Authorization": "Bearer \(safariToken)"]
        )
        XCTAssertEqual(persistedSafariPing, 200)
    }

    @MainActor
    func testAnnotateHoldDownloadTagAndPathTraversalRejectionBS01() async throws {
        let f = try await makeFixture()
        let rangeServer = try RangeServer(size: 1024)
        defer {
            rangeServer.stop()
            f.server.stop()
            UserDefaults.standard.removePersistentDomain(forName: f.suiteName)
            try? FileManager.default.removeItem(at: f.tempRoot)
        }

        let cliToken = f.authStore.currentAPIToken()
        let cliHeaders = ["X-Holen-Client": "cli", "Authorization": "Bearer \(cliToken)"]

        // Create a real file in watched Downloads, a nested file, and an escaping symlink.
        let reportURL = f.downloads.appendingPathComponent("report.pdf")
        try Data("%PDF-1.4 payload".utf8).write(to: reportURL)

        let subfolder = f.downloads.appendingPathComponent("Subfolder")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let nestedURL = subfolder.appendingPathComponent("nested.pdf")
        try Data("nested".utf8).write(to: nestedURL)

        let outsideTarget = f.tempRoot.appendingPathComponent("outside-secret.txt")
        try Data("secret".utf8).write(to: outsideTarget)
        let symlinkEscape = f.downloads.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideTarget)

        // Valid /v1/files/annotate.
        let (annotateStatus, annotateJSON) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/files/annotate",
            headers: cliHeaders,
            body: [
                "path": reportURL.path,
                "sourceApp": "Search",
                "url": "https://example.com/report.pdf",
                "tag": "q4-research",
            ]
        )
        XCTAssertEqual(annotateStatus, 200)
        XCTAssertEqual(annotateJSON["sourceApp"] as? String, "Search")
        XCTAssertEqual(annotateJSON["tag"] as? String, "q4-research")

        let storedMeta = await f.metadataStore.metadata(for: reportURL)
        XCTAssertEqual(storedMeta?.sourceApp, "Search")
        XCTAssertEqual(storedMeta?.tag, "q4-research")
        XCTAssertEqual(storedMeta?.primaryDomain, "example.com")

        // Valid /v1/files/hold -> SafetyGate defers file.
        let (holdStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/files/hold",
            headers: cliHeaders,
            body: ["path": reportURL.path, "seconds": 300]
        )
        XCTAssertEqual(holdStatus, 200)
        let holdDecision = await f.safetyGate.evaluateOnce(url: reportURL, in: f.downloads)
        guard case .wait(.held) = holdDecision else {
            return XCTFail("Expected SafetyGate to hold file, got \(holdDecision)")
        }

        // BS-01: Path traversal, outside paths, nested paths, and symlink escapes must return 403.
        for badPath in [
            "../../etc/passwd",
            "/etc/passwd",
            f.downloads.path + "/../../etc/passwd",
            nestedURL.path,
            symlinkEscape.path,
        ] {
            let (badAnnotate, _) = try await sendHTTP(
                method: "POST",
                port: f.port,
                path: "/v1/files/annotate",
                headers: cliHeaders,
                body: ["path": badPath, "sourceApp": "Terminal"]
            )
            XCTAssertEqual(badAnnotate, 403, "Expected 403 for annotate path \(badPath)")

            let (badHold, _) = try await sendHTTP(
                method: "POST",
                port: f.port,
                path: "/v1/files/hold",
                headers: cliHeaders,
                body: ["path": badPath, "seconds": 60]
            )
            XCTAssertEqual(badHold, 403, "Expected 403 for hold path \(badPath)")
        }
        let outsideMeta = await f.metadataStore.metadata(for: outsideTarget)
        XCTAssertNil(outsideMeta)

        // Valid /v1/download with sourceApp and tag.
        let (dlStatus, _) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/download",
            headers: cliHeaders,
            body: [
                "url": rangeServer.url.absoluteString,
                "fileName": "brief.pdf",
                "sourceApp": "Brave",
                "tag": "q4-research",
            ]
        )
        XCTAssertEqual(dlStatus, 200)
        XCTAssertEqual(f.manager.downloads.first?.sourceApp, "Brave")
        XCTAssertEqual(f.manager.downloads.first?.tag, "q4-research")
    }

    @MainActor
    func testHolenCLIGetAnnotateAndHoldSubcommands() async throws {
        let f = try await makeFixture()
        let rangeServer = try RangeServer(size: 512)
        defer {
            rangeServer.stop()
            f.server.stop()
            UserDefaults.standard.removePersistentDomain(forName: f.suiteName)
            try? FileManager.default.removeItem(at: f.tempRoot)
        }

        let exportURL = f.downloads.appendingPathComponent("export.csv")
        try Data("a,b\n1,2\n".utf8).write(to: exportURL)

        let env = [
            "HOLEN_PORT": String(f.port),
            "HOLEN_API_TOKEN": f.authStore.currentAPIToken(),
        ]

        // 1. holen get <url> --tag q4-research
        let getOpts = try HolenCLIParser.parse(
            arguments: ["get", rangeServer.url.absoluteString, "--tag", "q4-research", "--filename", "cli-report.pdf"],
            environment: env,
            currentDirectory: f.downloads
        )
        _ = try await HolenCLIRunner.execute(options: getOpts)
        XCTAssertEqual(f.manager.downloads.first?.sourceApp, "Terminal")
        XCTAssertEqual(f.manager.downloads.first?.tag, "q4-research")
        XCTAssertEqual(f.manager.downloads.first?.fileName, "cli-report.pdf")

        // 2. holen annotate <path> --source Search --tag q4-research
        let annotateOpts = try HolenCLIParser.parse(
            arguments: ["annotate", "export.csv", "--source", "Search", "--tag", "finance-q4"],
            environment: env,
            currentDirectory: f.downloads
        )
        _ = try await HolenCLIRunner.execute(options: annotateOpts)
        let meta = await f.metadataStore.metadata(for: exportURL)
        XCTAssertEqual(meta?.sourceApp, "Search")
        XCTAssertEqual(meta?.tag, "finance-q4")

        // 3. holen hold <path> --minutes 30 (reads token directly from 0600 token file)
        let holdOpts = try HolenCLIParser.parse(
            arguments: ["hold", exportURL.path, "--minutes", "30", "--port", String(f.port), "--token-file", f.authStore.apiTokenURL.path],
            environment: [:],
            currentDirectory: f.downloads
        )
        _ = try await HolenCLIRunner.execute(options: holdOpts)
        let holdDecision = await f.safetyGate.evaluateOnce(url: exportURL, in: f.downloads)
        guard case .wait(.held) = holdDecision else {
            return XCTFail("Expected CLI hold to register in SafetyGate, got \(holdDecision)")
        }

        // 4. holen hold on path outside watched root fails cleanly.
        let badHoldOpts = try HolenCLIParser.parse(
            arguments: ["hold", "/etc/passwd", "--seconds", "30"],
            environment: env,
            currentDirectory: f.downloads
        )
        do {
            _ = try await HolenCLIRunner.execute(options: badHoldOpts)
            XCTFail("Expected CLI hold outside watched folder to fail")
        } catch let error as HolenCLIError {
            guard case .httpError(let status, _) = error else {
                return XCTFail("Expected httpError, got \(error)")
            }
            XCTAssertEqual(status, 403)
        }
    }

    func testPerBrowserDiscoveryDeduplicatesAndIgnoresNonBrowsers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-discovery-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("AppsA")
        let dirB = root.appendingPathComponent("AppsB")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeApp(_ name: String, bundleID: String, in dir: URL) throws {
            let contents = dir.appendingPathComponent("\(name).app/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleName": name]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }

        try makeApp("Google Chrome", bundleID: "com.google.Chrome", in: dirA)
        try makeApp("Search", bundleID: "com.officecommun.search", in: dirA)
        try makeApp("Safari", bundleID: "com.apple.Safari", in: dirA)
        try makeApp("Obsidian", bundleID: "md.obsidian", in: dirA)
        try makeApp("Google Chrome Duplicate", bundleID: "com.google.Chrome", in: dirB)

        let discovered = BrowserCatalog.discoverInstalledBrowsers(searchDirectories: [dirA, dirB])
        XCTAssertEqual(discovered.map(\.id), [
            "com.google.Chrome",
            "com.officecommun.search",
            "com.apple.Safari",
        ])
        XCTAssertEqual(discovered.first?.appURL.lastPathComponent, "Google Chrome.app")
    }

    @MainActor
    func testPerBrowserConnectionsBackfillAndIndividualRevocation() async throws {
        let f = try await makeFixture()
        defer {
            f.server.stop()
            UserDefaults.standard.removePersistentDomain(forName: f.suiteName)
            try? FileManager.default.removeItem(at: f.tempRoot)
        }

        let chromeOrigin = "chrome-extension://\(LocalServer.defaultPinnedExtensionID)"
        let searchOrigin = "chrome-extension://olpnlnlpgigifiifhfhncpdnndnpggkj"
        let now = Date()

        // Installed synthetic browser catalog
        let installed = [
            InstalledBrowser(
                browser: BrowserCatalog.supportedBrowsers.first { $0.id == "com.google.Chrome" }!,
                appURL: URL(fileURLWithPath: "/Applications/Google Chrome.app")
            ),
            InstalledBrowser(
                browser: BrowserCatalog.supportedBrowsers.first { $0.id == "com.officecommun.search" }!,
                appURL: URL(fileURLWithPath: "/Applications/Search.app")
            ),
            InstalledBrowser(
                browser: BrowserCatalog.supportedBrowsers.first { $0.id == "com.brave.Browser" }!,
                appURL: URL(fileURLWithPath: "/Applications/Brave Browser.app")
            ),
            InstalledBrowser(
                browser: BrowserCatalog.supportedBrowsers.first { $0.id == "com.apple.Safari" }!,
                appURL: URL(fileURLWithPath: "/Applications/Safari.app")
            ),
        ]

        // 1. Pair two distinct Chrome profiles and Search via /v1/pair
        let (_, chromePair1) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": chromeOrigin],
            body: ["pairingCode": f.authStore.currentPairingCode(), "browserName": "Chrome", "instanceID": "chrome-prof-1"]
        )
        let chromeToken1 = try XCTUnwrap(chromePair1["token"] as? String)

        let (_, chromePair2) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": chromeOrigin],
            body: ["pairingCode": f.authStore.currentPairingCode(), "browserName": "Chrome", "instanceID": "chrome-prof-2"]
        )
        let chromeToken2 = try XCTUnwrap(chromePair2["token"] as? String)

        let (_, searchPair) = try await sendHTTP(
            method: "POST",
            port: f.port,
            path: "/v1/pair",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin],
            body: ["pairingCode": f.authStore.currentPairingCode(), "browserName": "Search", "instanceID": "search-prof-1"]
        )
        let searchToken = try XCTUnwrap(searchPair["token"] as? String)

        var st = Darwin.stat()
        XCTAssertEqual(stat(f.authStore.extensionConnectionsURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let rowsNow = BrowserCatalog.resolveRows(installedBrowsers: installed, connections: f.authStore.allConnections(), now: now)
        XCTAssertEqual(rowsNow.first { $0.id == "com.google.Chrome" }?.state, .connected(activeCount: 2, totalCount: 2))
        XCTAssertEqual(rowsNow.first { $0.id == "com.officecommun.search" }?.state, .connected(activeCount: 1, totalCount: 1))
        XCTAssertEqual(rowsNow.first { $0.id == "com.brave.Browser" }?.state, .notConnected)
        XCTAssertEqual(rowsNow.first { $0.id == "com.apple.Safari" }?.state, .notConnected)

        // Past active window -> Paired · Not active (never lost)
        let rowsLater = BrowserCatalog.resolveRows(
            installedBrowsers: installed,
            connections: f.authStore.allConnections(),
            now: now.addingTimeInterval(BrowserCatalog.activeConnectionWindow + 15)
        )
        XCTAssertEqual(rowsLater.first { $0.id == "com.google.Chrome" }?.state, .pairedInactive(totalCount: 2))

        // 2. Revoke only Chrome profile 1 -> Chrome profile 2 and Search stay connected (200), profile 1 returns 401
        let chromeConn1 = try XCTUnwrap(f.authStore.allConnections().first { $0.instanceID == "chrome-prof-1" })
        XCTAssertTrue(f.authStore.disconnectConnection(id: chromeConn1.id))

        let (c1Status, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": chromeOrigin, "Authorization": "Bearer \(chromeToken1)"]
        )
        XCTAssertEqual(c1Status, 401)

        let (c2Status, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": chromeOrigin, "Authorization": "Bearer \(chromeToken2)"]
        )
        XCTAssertEqual(c2Status, 200)

        // 3. Revoke Search -> removes Search origin too (returns 403 Forbidden instead of passing origin check)
        let searchConn = try XCTUnwrap(f.authStore.allConnections().first { $0.instanceID == "search-prof-1" })
        XCTAssertTrue(f.authStore.disconnectConnection(id: searchConn.id))
        let (searchAfterDisconnect, _) = try await sendHTTP(
            method: "GET",
            port: f.port,
            path: "/v1/ping",
            headers: ["X-Holen-Client": "extension", "Origin": searchOrigin, "Authorization": "Bearer \(searchToken)"]
        )
        XCTAssertEqual(searchAfterDisconnect, 403)

        // 4. Legacy token without extension-connections.json shows as "Other browser connection", then backfills on /v1/ping
        let legacySupport = f.tempRoot.appendingPathComponent("legacy-support")
        try FileManager.default.createDirectory(at: legacySupport, withIntermediateDirectories: true)
        let legacyToken = "legacy-hex-token-001"
        try JSONEncoder().encode([legacyToken]).write(to: legacySupport.appendingPathComponent("extension-tokens.json"))
        let legacyAuth = BridgeAuthStore(supportDirectory: legacySupport)
        let legacyRowsBefore = BrowserCatalog.resolveRows(installedBrowsers: installed, connections: legacyAuth.allConnections())
        let otherRow = try XCTUnwrap(legacyRowsBefore.first { $0.isOtherConnectionRow })
        XCTAssertEqual(otherRow.title, "Other browser connection")
        XCTAssertEqual(otherRow.state, .pairedInactive(totalCount: 1))

        legacyAuth.recordExtensionActivity(
            token: legacyToken,
            origin: searchOrigin,
            browserName: "Search",
            instanceID: "search-upgraded",
            now: now
        )
        let legacyRowsAfter = BrowserCatalog.resolveRows(installedBrowsers: installed, connections: legacyAuth.allConnections(), now: now)
        XCTAssertFalse(legacyRowsAfter.contains { $0.isOtherConnectionRow })
        XCTAssertEqual(legacyRowsAfter.first { $0.id == "com.officecommun.search" }?.state, .connected(activeCount: 1, totalCount: 1))
    }

    func testConnectedBrowsersSortToTopForDisplay() {
        func row(_ id: String, _ state: BrowserConnectionState) -> BrowserRowModel {
            BrowserRowModel(id: id, installedBrowser: nil, title: id, state: state, connections: [])
        }
        let rows = [
            row("chrome", .notConnected),
            row("brave", .pairedInactive(totalCount: 1)),
            row("search", .connected(activeCount: 1, totalCount: 1)),
            row("arc", .setupUnavailable),
            row("dia", .connected(activeCount: 1, totalCount: 2)),
        ]
        // Connected first (stable within the tier), then paired-inactive,
        // then not-connected, then setup-unavailable.
        XCTAssertEqual(
            BrowserCatalog.sortedForDisplay(rows).map(\.id),
            ["search", "dia", "brave", "chrome", "arc"]
        )

        // Checking is transient (every row during Refresh): order is kept,
        // so a refresh never shuffles the list.
        let checking = rows.map { row($0.id, .checking) }
        XCTAssertEqual(
            BrowserCatalog.sortedForDisplay(checking).map(\.id),
            rows.map(\.id)
        )
    }

    func testPairingCodeCooldownLifecycleAndCodeValidity() throws {
        var cooldown = PairingCodeCooldown()
        XCTAssertEqual(cooldown.durationSeconds, 30)
        XCTAssertEqual(cooldown.remainingSeconds, 30)
        XCTAssertFalse(cooldown.isEnabled)
        XCTAssertEqual(cooldown.buttonLabel, "Generate again in 30s")

        cooldown.tick()
        XCTAssertEqual(cooldown.remainingSeconds, 29)
        XCTAssertFalse(cooldown.isEnabled)
        XCTAssertEqual(cooldown.buttonLabel, "Generate again in 29s")

        for _ in 0..<29 {
            cooldown.tick()
        }
        XCTAssertEqual(cooldown.remainingSeconds, 0)
        XCTAssertTrue(cooldown.isEnabled)
        XCTAssertEqual(cooldown.buttonLabel, "Generate again")

        // Extra ticks never drop below zero.
        cooldown.tick()
        XCTAssertEqual(cooldown.remainingSeconds, 0)
        XCTAssertTrue(cooldown.isEnabled)

        // Reset restores the 30-second cooldown.
        cooldown.reset()
        XCTAssertEqual(cooldown.remainingSeconds, 30)
        XCTAssertFalse(cooldown.isEnabled)
        XCTAssertEqual(cooldown.buttonLabel, "Generate again in 30s")

        // Pairing code stays valid until paired or explicitly rotated.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-cooldown-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let authStore = BridgeAuthStore(supportDirectory: tempDir)
        let originalCode = authStore.currentPairingCode()
        XCTAssertEqual(authStore.currentPairingCode(), originalCode)
        let rotatedCode = authStore.rotatePairingCode()
        XCTAssertNotEqual(rotatedCode, originalCode)
        XCTAssertEqual(authStore.currentPairingCode(), rotatedCode)
    }
}
