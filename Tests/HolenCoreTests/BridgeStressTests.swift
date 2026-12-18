import Foundation
import XCTest
@testable import HolenCore

final class BridgeStressTests: XCTestCase {
    func testConcurrentBridgeRequestsAndMalformedPayloads() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HolenBridgeStress-\(UUID().uuidString)", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.siddhanth.holen.bridgestress.\(UUID().uuidString)"
        let manager = await MainActor.run {
            let defaults = UserDefaults(suiteName: suiteName)!
            return DownloadManager(supportDirectory: support, defaults: defaults)
        }
        let authStore = BridgeAuthStore(supportDirectory: support)

        actor AnnotationCollector {
            var items: [FileAnnotationRequest] = []
            var holds: [(URL, Double)] = []
            func addAnnotation(_ req: FileAnnotationRequest) { items.append(req) }
            func addHold(_ url: URL, _ seconds: Double) { holds.append((url, seconds)) }
            func counts() -> (Int, Int) { (items.count, holds.count) }
        }
        let collector = AnnotationCollector()

        let handler = ExtensionAPI.handler(
            for: manager,
            authStore: authStore,
            watchedRoots: { [downloads] },
            mediaEnabled: { false },
            onAnnotate: { await collector.addAnnotation($0) },
            onHold: { await collector.addHold($0, $1) },
            onRequest: { _ in }
        )

        let server = LocalServer(port: 0, authStore: authStore, handler: handler)
        let port = try await server.startAndWait()
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!

        // Pair once with valid code; second reuse must be rejected.
        let pairingCode = authStore.currentPairingCode()
        var pairReq = URLRequest(url: baseURL.appendingPathComponent("v1/pair"))
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.setValue("extension", forHTTPHeaderField: LocalServer.clientHeaderName)
        pairReq.setValue("chrome-extension://\(LocalServer.defaultPinnedExtensionID)", forHTTPHeaderField: "Origin")
        pairReq.httpBody = try JSONSerialization.data(withJSONObject: ["pairingCode": pairingCode])

        let (pairData, pairResp) = try await URLSession.shared.data(for: pairReq)
        XCTAssertEqual((pairResp as? HTTPURLResponse)?.statusCode, 200)
        let pairObj = try JSONSerialization.jsonObject(with: pairData) as? [String: Any]
        let extToken = try XCTUnwrap(pairObj?["token"] as? String)

        let (_, replayResp) = try await URLSession.shared.data(for: pairReq)
        XCTAssertEqual((replayResp as? HTTPURLResponse)?.statusCode, 403)

        let cliToken = authStore.currentAPIToken()

        // Create 15 real files in the watched folder for concurrent annotation/hold.
        var files: [URL] = []
        for idx in 0..<15 {
            let file = downloads.appendingPathComponent("item-\(idx).pdf")
            try Data("pdf-\(idx)".utf8).write(to: file)
            files.append(file)
        }

        // Fire 40 concurrent mixed requests (valid, traversal, unauthorized, OPTIONS, malformed).
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<15 {
                let file = files[idx]
                group.addTask {
                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/files/annotate"))
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(cliToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("cli", forHTTPHeaderField: LocalServer.clientHeaderName)
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "path": file.path,
                        "sourceApp": "Terminal",
                        "url": "https://example.test/doc-\(idx).pdf",
                        "tag": "stress-\(idx)"
                    ])
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
                }
            }

            for idx in 0..<10 {
                let file = files[idx]
                group.addTask {
                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/files/hold"))
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(cliToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("cli", forHTTPHeaderField: LocalServer.clientHeaderName)
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "path": file.path,
                        "seconds": 30
                    ])
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
                }
            }

            for _ in 0..<5 {
                group.addTask {
                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/files/annotate"))
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(cliToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("cli", forHTTPHeaderField: LocalServer.clientHeaderName)
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "path": downloads.appendingPathComponent("../../etc/passwd").path,
                        "sourceApp": "Terminal"
                    ])
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 403)
                }
            }

            for _ in 0..<5 {
                group.addTask {
                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/files/annotate"))
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(extToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("extension", forHTTPHeaderField: LocalServer.clientHeaderName)
                    req.setValue("chrome-extension://\(LocalServer.defaultPinnedExtensionID)", forHTTPHeaderField: "Origin")
                    req.httpBody = Data("{not-valid-json".utf8)
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 400)
                }
            }

            for _ in 0..<5 {
                group.addTask {
                    var req = URLRequest(url: baseURL.appendingPathComponent("v1/ping"))
                    req.httpMethod = "OPTIONS"
                    req.setValue("https://evil.example", forHTTPHeaderField: "Origin")
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 403)
                }
            }

            try await group.waitForAll()
        }

        let (annotationCount, holdCount) = await collector.counts()
        XCTAssertEqual(annotationCount, 15)
        XCTAssertEqual(holdCount, 10)
    }
}
