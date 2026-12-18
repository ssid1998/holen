import Darwin
import Foundation

/// Writes macOS quarantine (`com.apple.quarantine`) and source URL (`com.apple.metadata:kMDItemWhereFroms`)
/// extended attributes onto downloads finalized by Holen (fix F4).
public enum DownloadMetadataWriter {
    public static let quarantineAttribute = "com.apple.quarantine"
    public static let whereFromsAttribute = "com.apple.metadata:kMDItemWhereFroms"

    public static func apply(
        to fileURL: URL,
        source: Source,
        agentName: String?,
        timestamp: Date = Date(),
        quarantineID: UUID = UUID()
    ) {
        let urls = whereFromURLs(for: source)
        if !urls.isEmpty,
           let plist = try? PropertyListSerialization.data(fromPropertyList: urls, format: .binary, options: 0) {
            setXattr(whereFromsAttribute, data: plist, at: fileURL)
        }

        let sanitizedAgent = sanitizeAgentName(agentName)
        let hexTime = String(format: "%08x", UInt32(max(0, timestamp.timeIntervalSince1970)))
        let quarantineValue = "0081;\(hexTime);\(sanitizedAgent);\(quarantineID.uuidString)"
        setXattr(quarantineAttribute, data: Data(quarantineValue.utf8), at: fileURL)
    }

    public static func whereFromURLs(for source: Source) -> [String] {
        var result: [String] = []
        switch source {
        case .direct(let url, let referrer):
            result.append(url.absoluteString)
            if let referrer = referrer?.trimmingCharacters(in: .whitespacesAndNewlines),
               !referrer.isEmpty,
               referrer != url.absoluteString {
                result.append(referrer)
            }
        case .media(let page, _):
            result.append(page.absoluteString)
        }
        return result
    }

    private static func sanitizeAgentName(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ";", with: " ")
        return trimmed.isEmpty ? "Holen" : trimmed
    }

    private static func setXattr(_ name: String, data: Data, at url: URL) {
        _ = data.withUnsafeBytes { ptr in
            setxattr(url.path, name, ptr.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }
    }
}
