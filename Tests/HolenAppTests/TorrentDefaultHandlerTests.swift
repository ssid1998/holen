import Foundation
import XCTest
@testable import HolenAppSupport

final class TorrentDefaultHandlerTests: XCTestCase {

    func testIsDefaultRequiresBothHandlersToBeOurs() {
        typealias H = TorrentDefaultHandler
        XCTAssertTrue(H.isDefault(magnetHandlerBundleID: "com.siddhanth.holen", torrentHandlerBundleID: "com.siddhanth.holen", ownBundleID: "com.siddhanth.holen"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "com.other.app", torrentHandlerBundleID: "com.siddhanth.holen", ownBundleID: "com.siddhanth.holen"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "com.siddhanth.holen", torrentHandlerBundleID: nil, ownBundleID: "com.siddhanth.holen"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "", torrentHandlerBundleID: "", ownBundleID: ""))
    }

    func testBuildScriptDeclaresMagnetSchemeAndTorrentType() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("<string>magnet</string>"))
        XCTAssertTrue(script.contains("com.siddhanth.holen.torrent"))
        XCTAssertTrue(script.contains("application/x-bittorrent"))
        XCTAssertTrue(script.contains("public.filename-extension"))
    }

    func testLiveReadbackDoesNotCrash() {
        _ = TorrentDefaultHandler.currentMagnetHandlerBundleID()
        _ = TorrentDefaultHandler.currentTorrentHandlerBundleID()
        _ = TorrentDefaultHandler.isDefaultNow()
    }
}

extension TorrentDefaultHandlerTests {
    func testBuildScriptDeclaresTorrentDocumentTypeWithOwnerRank() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("CFBundleDocumentTypes"))
        XCTAssertTrue(script.contains("LSHandlerRank"))
        XCTAssertTrue(script.contains("<string>Owner</string>"))
        XCTAssertTrue(script.contains("LSItemContentTypes"))
        XCTAssertTrue(script.contains("CFBundleTypeRole"))
    }

    func testMakeDefaultAttemptsTorrentEvenWhenMagnetFails() async {
        var torrentAttempted = false
        let outcome = await TorrentDefaultHandler.makeDefault(
            registerMagnet: { throw NSError(domain: "test", code: 1) },
            registerTorrent: { torrentAttempted = true }
        )
        XCTAssertFalse(outcome.magnet)
        XCTAssertTrue(outcome.torrent)
        XCTAssertFalse(outcome.bothSet)
        XCTAssertTrue(outcome.anySet)
        XCTAssertTrue(torrentAttempted)
    }

    func testMakeDefaultAttemptsMagnetEvenWhenTorrentFails() async {
        var magnetAttempted = false
        let outcome = await TorrentDefaultHandler.makeDefault(
            registerMagnet: { magnetAttempted = true },
            registerTorrent: { throw NSError(domain: "test", code: 2) }
        )
        XCTAssertTrue(outcome.magnet)
        XCTAssertFalse(outcome.torrent)
        XCTAssertFalse(outcome.bothSet)
        XCTAssertTrue(magnetAttempted)
    }

    func testHandlerLabelNamesOtherAppAndHandlesMissingHandler() {
        typealias H = TorrentDefaultHandler
        let own = "com.siddhanth.holen"
        XCTAssertEqual(H.handlerLabel(H.HandlerInfo(bundleID: own, displayName: "Holen"), ownBundleID: own), "Holen")
        XCTAssertEqual(H.handlerLabel(H.HandlerInfo(bundleID: "com.transmission", displayName: "Transmission"), ownBundleID: own), "Transmission")
        XCTAssertEqual(H.handlerLabel(H.HandlerInfo(bundleID: nil, displayName: nil), ownBundleID: own), "No app set")
        XCTAssertEqual(H.handlerLabel(H.HandlerInfo(bundleID: "com.other", displayName: nil), ownBundleID: own), "com.other")
    }
}
