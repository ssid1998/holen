import AppKit
import Foundation
import UniformTypeIdentifiers

/// Makes Holen the system handler for `magnet:` links and `.torrent`
/// files, and reads back whether it currently is. Registration only
/// takes effect when the app bundle declares the scheme/type (see
/// Info.plist in scripts/build-app.sh).
public enum TorrentDefaultHandler {

    public static let magnetScheme = "magnet"
    public static let torrentTypeIdentifier = "com.siddhanth.holen.torrent"

    public static var torrentContentType: UTType {
        UTType(torrentTypeIdentifier) ?? .data
    }

    public static var ownBundleID: String {
        Bundle.main.bundleIdentifier ?? ""
    }

    /// Result of registering Holen as the default torrent handler.
    /// Magnet links and `.torrent` files are set independently: one
    /// succeeding must never hide (or be hidden by) the other failing.
    public struct MakeDefaultOutcome: Equatable, Sendable {
        public let magnet: Bool
        public let torrent: Bool
        public init(magnet: Bool, torrent: Bool) {
            self.magnet = magnet
            self.torrent = torrent
        }
        public var bothSet: Bool { magnet && torrent }
        public var anySet: Bool { magnet || torrent }
    }

    /// Who currently opens a kind of torrent thing, for status rows.
    public struct HandlerInfo: Equatable, Sendable {
        public let bundleID: String?
        public let displayName: String?
        public init(bundleID: String?, displayName: String?) {
            self.bundleID = bundleID
            self.displayName = displayName
        }
    }

    /// Plain status wording for one handler row: "Holen", the other
    /// app's name, or "No app set". Pure so UI and tests share it.
    public static func handlerLabel(_ info: HandlerInfo, ownBundleID: String) -> String {
        guard let bundleID = info.bundleID, !bundleID.isEmpty else { return "No app set" }
        if !ownBundleID.isEmpty, bundleID == ownBundleID { return "Holen" }
        if let name = info.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return bundleID
    }

    /// Registers Holen for magnet links and .torrent files independently
    /// and reports both outcomes. Never short-circuits: a magnet failure
    /// still attempts the .torrent registration and vice versa.
    public static func makeDefault() async -> MakeDefaultOutcome {
        let appURL = Bundle.main.bundleURL
        return await makeDefault(
            registerMagnet: { try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: magnetScheme) },
            registerTorrent: { try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: torrentContentType) }
        )
    }

    /// Test seam: injectable registration steps, real ones in `makeDefault()`.
    static func makeDefault(
        registerMagnet: () async throws -> Void,
        registerTorrent: () async throws -> Void
    ) async -> MakeDefaultOutcome {
        var magnet = false
        var torrent = false
        do { try await registerMagnet(); magnet = true } catch { magnet = false }
        do { try await registerTorrent(); torrent = true } catch { torrent = false }
        return MakeDefaultOutcome(magnet: magnet, torrent: torrent)
    }

    /// Registers, then polls the readback briefly: LaunchServices can
    /// lag a beat after a set, so one immediate read can wrongly stay
    /// "not set". Returns the registration outcome plus final readback.
    public static func makeDefaultAndPoll(maxAttempts: Int = 6, delayNanoseconds: UInt64 = 300_000_000) async -> MakeDefaultOutcome {
        let outcome = await makeDefault()
        guard !outcome.bothSet else { return outcome }
        var attempts = 0
        while attempts < maxAttempts {
            attempts += 1
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            if isDefaultNow() { return MakeDefaultOutcome(magnet: true, torrent: true) }
        }
        return outcome
    }

    /// Pure decision used by the UI (and unit tests): Holen counts as
    /// the default only when BOTH handlers resolve to its bundle id.
    public static func isDefault(magnetHandlerBundleID: String?, torrentHandlerBundleID: String?, ownBundleID: String) -> Bool {
        !ownBundleID.isEmpty
            && magnetHandlerBundleID == ownBundleID
            && torrentHandlerBundleID == ownBundleID
    }

    public static func currentMagnetHandler() -> HandlerInfo { info(for: currentMagnetApplicationURL()) }
    public static func currentTorrentHandler() -> HandlerInfo { info(for: currentTorrentApplicationURL()) }

    public static func currentMagnetHandlerBundleID() -> String? {
        bundleID(of: currentMagnetApplicationURL())
    }

    public static func currentTorrentHandlerBundleID() -> String? {
        bundleID(of: currentTorrentApplicationURL())
    }

    private static func currentMagnetApplicationURL() -> URL? {
        guard let url = URL(string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000") else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: url)
    }

    private static func currentTorrentApplicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: torrentContentType)
    }

    public static func isDefaultNow() -> Bool {
        isDefault(magnetHandlerBundleID: currentMagnetHandlerBundleID(),
                  torrentHandlerBundleID: currentTorrentHandlerBundleID(),
                  ownBundleID: ownBundleID)
    }

    private static func info(for appURL: URL?) -> HandlerInfo {
        guard let appURL else { return HandlerInfo(bundleID: nil, displayName: nil) }
        var name = FileManager.default.displayName(atPath: appURL.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        return HandlerInfo(bundleID: bundleID(of: appURL), displayName: name)
    }

    private static func bundleID(of appURL: URL?) -> String? {
        guard let appURL else { return nil }
        return Bundle(url: appURL)?.bundleIdentifier
    }
}
