import AppKit
import Foundation
import UniformTypeIdentifiers

/// Makes Holen the system handler for `magnet:` links and `.torrent`
/// files, and reads back whether it currently is. Registration only
/// takes effect when the app bundle declares the scheme/type (see
/// Info.plist in scripts/build-app.sh).
public enum TorrentDefaultHandler {

    public static let magnetScheme = "magnet"
    public static let torrentTypeIdentifier = "com.siddhanth.stow.torrent"

    public static var torrentContentType: UTType {
        UTType(torrentTypeIdentifier) ?? .data
    }

    public static var ownBundleID: String {
        Bundle.main.bundleIdentifier ?? ""
    }

    /// Pure decision used by the UI (and unit tests): Holen counts as
    /// the default only when BOTH handlers resolve to its bundle id.
    public static func isDefault(magnetHandlerBundleID: String?, torrentHandlerBundleID: String?, ownBundleID: String) -> Bool {
        !ownBundleID.isEmpty
            && magnetHandlerBundleID == ownBundleID
            && torrentHandlerBundleID == ownBundleID
    }

    public static func currentMagnetHandlerBundleID() -> String? {
        guard let url = URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000") else { return nil }
        return bundleID(of: NSWorkspace.shared.urlForApplication(toOpen: url))
    }

    public static func currentTorrentHandlerBundleID() -> String? {
        bundleID(of: NSWorkspace.shared.urlForApplication(toOpen: torrentContentType))
    }

    public static func isDefaultNow() -> Bool {
        isDefault(magnetHandlerBundleID: currentMagnetHandlerBundleID(),
                  torrentHandlerBundleID: currentTorrentHandlerBundleID(),
                  ownBundleID: ownBundleID)
    }

    /// Registers Holen for both magnet links and .torrent files.
    /// Returns whether both registrations succeeded.
    public static func makeDefault() async -> Bool {
        let appURL = Bundle.main.bundleURL
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: magnetScheme)
            try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: torrentContentType)
            return true
        } catch {
            return false
        }
    }

    private static func bundleID(of appURL: URL?) -> String? {
        guard let appURL else { return nil }
        return Bundle(url: appURL)?.bundleIdentifier
    }
}
