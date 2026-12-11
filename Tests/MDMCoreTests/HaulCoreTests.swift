import AVFoundation
import XCTest
@testable import MDMCore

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
        XCTAssertEqual(StreamJob.parseProgress("MDM 1048576 NA 4194304.5 250000.0"), .init(received: 1_048_576, total: 4_194_304, speed: 250_000))
        XCTAssertEqual(StreamJob.parseProgress("MDM 10 20 NA NA"), .init(received: 10, total: 20, speed: 0))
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
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: SecureDNSProxy.enabledKey)
        defer {
            if let previous { defaults.set(previous, forKey: SecureDNSProxy.enabledKey) }
            else { defaults.removeObject(forKey: SecureDNSProxy.enabledKey) }
        }
        defaults.removeObject(forKey: SecureDNSProxy.enabledKey)
        XCTAssertNil(SecureDNSProxy.shared.activePort)
    }

    func testDownloadsByteExactThroughTheRelay() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: SecureDNSProxy.enabledKey)
        defaults.set(true, forKey: SecureDNSProxy.enabledKey)
        defer {
            if let previous { defaults.set(previous, forKey: SecureDNSProxy.enabledKey) }
            else { defaults.removeObject(forKey: SecureDNSProxy.enabledKey) }
        }
        let proxy = SecureDNSProxy.shared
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
            PartTransfer(part: Part(url: components.url!), fileURL: file, maxConnections: 8) { continuation.resume(returning: $0) }.start()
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
        XCTAssertEqual(tls.errorDescription, "This site's security certificate isn't trusted by macOS, so MDM won't download from it")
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
    private func request(host: String?, origin: String? = nil, client: String? = "extension") -> LocalServer.Request {
        var headers: [String: String] = [:]
        headers["host"] = host
        headers["origin"] = origin
        headers["x-mdm-client"] = client
        return LocalServer.Request(method: "GET", path: "/v1/ping", headers: headers, body: Data())
    }

    func testOnlyTheExtensionOnLoopbackIsTrusted() {
        XCTAssertTrue(LocalServer.isTrusted(request(host: "127.0.0.1:47321", origin: "chrome-extension://abc")))
        XCTAssertTrue(LocalServer.isTrusted(request(host: "127.0.0.1:47321")))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "evil.example:47321")), "DNS rebinding")
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:47321", origin: "https://evil.example")))
        XCTAssertFalse(LocalServer.isTrusted(request(host: "127.0.0.1:47321", client: nil)))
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
        let head = "POST /v1/download HTTP/1.1\r\nX-MDM-Client: extension\r\nContent-Length: 4\r\n\r\n"
        XCTAssertNil(LocalServer.parse(Data((head + "ab").utf8)))
        let request = LocalServer.parse(Data((head + "abcd").utf8))
        XCTAssertEqual(request?.headers["x-mdm-client"], "extension")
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
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: MediaResolver.enabledKey)
        defer {
            if let previous { defaults.set(previous, forKey: MediaResolver.enabledKey) }
            else { defaults.removeObject(forKey: MediaResolver.enabledKey) }
        }
        defaults.removeObject(forKey: MediaResolver.enabledKey)
        XCTAssertFalse(MediaResolver.isEnabled)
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
        try Data("hello-stow".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // SHA-256 of "hello-stow"
        let expected = "7a4f7883efdb89c72f4b8c3f41a2b0d8c0f00000000000000000000000000000"
        XCTAssertThrowsError(try MediaResolver.verifySHA256(fileURL: tmp, expectedHex: expected))
    }
}

import StowOrganizer

final class DownloadOrganizerIntegrationTests: XCTestCase {
    @MainActor
    private func makeIsolatedManager(tempRoot: URL) -> (DownloadManager, URL, URL, String) {
        let support = tempRoot.appendingPathComponent("Support")
        let downloads = tempRoot.appendingPathComponent("Downloads")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let suiteName = "com.siddhanth.stow.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(downloads.path, forKey: "downloadDirectory")
        let manager = DownloadManager(supportDirectory: support, defaults: defaults)
        return (manager, support, downloads, suiteName)
    }

    @MainActor
    func testF3F4F5InFlightRegistrationQuarantineMetadataAndDestinationSync() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StowMDMCoreTests-\(UUID().uuidString)")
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
            .appendingPathComponent("StowF3Gate-\(UUID().uuidString)")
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
