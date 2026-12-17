import Foundation
import XCTest
@testable import StowAppSupport

final class TorrentDefaultHandlerTests: XCTestCase {

    func testIsDefaultRequiresBothHandlersToBeOurs() {
        typealias H = TorrentDefaultHandler
        XCTAssertTrue(H.isDefault(magnetHandlerBundleID: "com.siddhanth.stow", torrentHandlerBundleID: "com.siddhanth.stow", ownBundleID: "com.siddhanth.stow"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "com.other.app", torrentHandlerBundleID: "com.siddhanth.stow", ownBundleID: "com.siddhanth.stow"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "com.siddhanth.stow", torrentHandlerBundleID: nil, ownBundleID: "com.siddhanth.stow"))
        XCTAssertFalse(H.isDefault(magnetHandlerBundleID: "", torrentHandlerBundleID: "", ownBundleID: ""))
    }

    func testBuildScriptDeclaresMagnetSchemeAndTorrentType() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("<string>magnet</string>"))
        XCTAssertTrue(script.contains("com.siddhanth.stow.torrent"))
        XCTAssertTrue(script.contains("application/x-bittorrent"))
        XCTAssertTrue(script.contains("public.filename-extension"))
    }

    func testLiveReadbackDoesNotCrash() {
        _ = TorrentDefaultHandler.currentMagnetHandlerBundleID()
        _ = TorrentDefaultHandler.currentTorrentHandlerBundleID()
        _ = TorrentDefaultHandler.isDefaultNow()
    }
}
