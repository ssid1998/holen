import Foundation

/// A cookie as `chrome.cookies` reports it.
public struct BrowserCookie: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var secure: Bool
    public var expirationDate: Double?

    /// The cookies.txt format yt-dlp reads.
    static func netscapeFile(_ cookies: [BrowserCookie]) -> String {
        var lines = ["# Netscape HTTP Cookie File"]
        for c in cookies where !c.name.contains(where: \.isNewline) && !c.value.contains(where: \.isNewline) {
            let subdomains = c.domain.hasPrefix(".") ? "TRUE" : "FALSE"
            let expiry = Int(c.expirationDate ?? 0)
            lines.append([c.domain, subdomains, c.path, c.secure ? "TRUE" : "FALSE", String(expiry), c.name, c.value].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
