import Foundation

public enum TorrentValidationError: LocalizedError, Equatable, Sendable {
    case invalidMagnetScheme
    case missingExactTopic
    case invalidInfoHash(String)
    case invalidTrackerURL(String)
    case missingTorrentFile(URL)
    case invalidTorrentExtension(String)
    case emptyTorrentFile
    case torrentFileTooLarge(Int)
    case malformedBencode(String)
    case missingInfoDictionary
    case missingRequiredInfoField(String)
    case invalidName(String)
    case invalidPieceLength
    case invalidPiecesLength
    case invalidFileEntry

    public var errorDescription: String? {
        switch self {
        case .invalidMagnetScheme:
            "Magnet URI must start with magnet:?"
        case .missingExactTopic:
            "Magnet URI is missing a valid xt=urn:btih or xt=urn:btmh info hash"
        case .invalidInfoHash(let raw):
            "Invalid BitTorrent info hash: \(raw)"
        case .invalidTrackerURL(let raw):
            "Invalid or unsupported tracker URL: \(raw)"
        case .missingTorrentFile(let url):
            "Torrent file not found at \(url.path)"
        case .invalidTorrentExtension(let ext):
            "Expected a .torrent file, got .\(ext)"
        case .emptyTorrentFile:
            "Torrent file is empty"
        case .torrentFileTooLarge(let bytes):
            "Torrent file exceeds maximum metadata size (\(bytes) bytes)"
        case .malformedBencode(let detail):
            "Malformed .torrent bencode metadata: \(detail)"
        case .missingInfoDictionary:
            "Torrent metadata is missing the required info dictionary"
        case .missingRequiredInfoField(let field):
            "Torrent info dictionary is missing required field '\(field)'"
        case .invalidName(let name):
            "Torrent name is empty or unsafe: \(name)"
        case .invalidPieceLength:
            "Torrent piece length must be a positive integer"
        case .invalidPiecesLength:
            "Torrent pieces byte string must be a non-empty multiple of 20 bytes"
        case .invalidFileEntry:
            "Torrent multi-file entry has invalid length or path"
        }
    }
}

/// Normalized BitTorrent v1 (SHA-1) or v2 (SHA-256) info hash.
public enum TorrentInfoHash: Codable, Equatable, Hashable, Sendable {
    case v1(String)
    case v2(String)

    public var hexString: String {
        switch self {
        case .v1(let hex), .v2(let hex):
            hex
        }
    }
}

/// Result of validating a `magnet:` URI before handing it to a `TorrentEngine`.
public struct ValidatedMagnetLink: Codable, Equatable, Hashable, Sendable {
    public let rawURI: String
    public let infoHash: TorrentInfoHash
    public let displayName: String?
    public let trackers: [URL]
    public let exactLength: Int64?

    public init(
        rawURI: String,
        infoHash: TorrentInfoHash,
        displayName: String?,
        trackers: [URL],
        exactLength: Int64?
    ) {
        self.rawURI = rawURI
        self.infoHash = infoHash
        self.displayName = displayName
        self.trackers = trackers
        self.exactLength = exactLength
    }
}

/// Result of validating a `.torrent` metainfo file before handing it to a `TorrentEngine`.
public struct ValidatedTorrentMetadata: Codable, Equatable, Sendable {
    public let fileURL: URL?
    public let name: String
    public let pieceLength: Int64
    public let pieceCount: Int
    public let totalLength: Int64
    public let fileCount: Int
    public let isMultiFile: Bool
    public let trackers: [URL]
    public let isPrivate: Bool

    public init(
        fileURL: URL?,
        name: String,
        pieceLength: Int64,
        pieceCount: Int,
        totalLength: Int64,
        fileCount: Int,
        isMultiFile: Bool,
        trackers: [URL],
        isPrivate: Bool
    ) {
        self.fileURL = fileURL
        self.name = name
        self.pieceLength = pieceLength
        self.pieceCount = pieceCount
        self.totalLength = totalLength
        self.fileCount = fileCount
        self.isMultiFile = isMultiFile
        self.trackers = trackers
        self.isPrivate = isPrivate
    }
}

/// Zero-dependency validation helpers for `magnet:` URIs and `.torrent` bencode files.
public enum TorrentValidator {
    /// Safety cap for `.torrent` metadata files (32 MiB) to prevent memory exhaustion on hostile inputs.
    public static let maxTorrentFileBytes = 32 * 1024 * 1024
    private static let allowedTrackerSchemes: Set<String> = ["http", "https", "udp", "ws", "wss"]

    public static func validateMagnet(_ raw: String) throws -> ValidatedMagnetLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "magnet" else {
            throw TorrentValidationError.invalidMagnetScheme
        }

        let items = components.queryItems ?? []
        var parsedHash: TorrentInfoHash?
        var displayName: String?
        var trackers: [URL] = []
        var seenTrackers: Set<String> = []
        var exactLength: Int64?

        for item in items {
            let key = item.name.lowercased()
            let value = item.value ?? ""

            if key == "xt" || key.hasPrefix("xt.") {
                if let candidate = try parseExactTopic(value) {
                    if parsedHash == nil {
                        parsedHash = candidate
                    }
                }
            } else if key == "dn", !value.isEmpty {
                displayName = value.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if key == "tr", !value.isEmpty {
                guard let url = validateTrackerURLString(value) else {
                    throw TorrentValidationError.invalidTrackerURL(value)
                }
                if seenTrackers.insert(url.absoluteString).inserted {
                    trackers.append(url)
                }
            } else if key == "xl", !value.isEmpty, let len = Int64(value), len > 0 {
                exactLength = len
            }
        }

        guard let infoHash = parsedHash else {
            throw TorrentValidationError.missingExactTopic
        }

        return ValidatedMagnetLink(
            rawURI: trimmed,
            infoHash: infoHash,
            displayName: displayName,
            trackers: trackers,
            exactLength: exactLength
        )
    }

    public static func validateTorrentFile(
        at url: URL,
        fileManager: FileManager = .default
    ) throws -> ValidatedTorrentMetadata {
        guard url.isFileURL, fileManager.fileExists(atPath: url.path) else {
            throw TorrentValidationError.missingTorrentFile(url)
        }
        let ext = url.pathExtension.lowercased()
        guard ext == "torrent" else {
            throw TorrentValidationError.invalidTorrentExtension(ext)
        }
        let attrs = try? fileManager.attributesOfItem(atPath: url.path)
        if let size = (attrs?[.size] as? NSNumber)?.intValue, size > maxTorrentFileBytes {
            throw TorrentValidationError.torrentFileTooLarge(size)
        }
        let data = try Data(contentsOf: url)
        return try validateTorrentData(data, fileURL: url)
    }

    public static func validateTorrentData(
        _ data: Data,
        fileURL: URL? = nil
    ) throws -> ValidatedTorrentMetadata {
        guard !data.isEmpty else {
            throw TorrentValidationError.emptyTorrentFile
        }
        guard data.count <= maxTorrentFileBytes else {
            throw TorrentValidationError.torrentFileTooLarge(data.count)
        }

        var parser = BencodeParser(data: data)
        let root = try parser.parseRoot()

        guard case .dictionary(let rootDict) = root else {
            throw TorrentValidationError.malformedBencode("root value must be a dictionary")
        }
        guard case .dictionary(let infoDict)? = rootDict["info"] else {
            throw TorrentValidationError.missingInfoDictionary
        }

        guard case .bytes(let nameBytes)? = infoDict["name"],
              let name = String(data: nameBytes, encoding: .utf8) else {
            throw TorrentValidationError.missingRequiredInfoField("name")
        }
        try validateSafePathComponent(name)

        guard case .integer(let pieceLength)? = infoDict["piece length"] else {
            throw TorrentValidationError.missingRequiredInfoField("piece length")
        }
        guard pieceLength > 0 else {
            throw TorrentValidationError.invalidPieceLength
        }

        let totalLength: Int64
        let fileCount: Int
        let isMultiFile: Bool

        if case .integer(let singleLength)? = infoDict["length"] {
            guard singleLength > 0 else {
                throw TorrentValidationError.invalidFileEntry
            }
            totalLength = singleLength
            fileCount = 1
            isMultiFile = false
        } else if case .list(let filesList)? = infoDict["files"] {
            guard !filesList.isEmpty else {
                throw TorrentValidationError.invalidFileEntry
            }
            var sum: Int64 = 0
            for entry in filesList {
                guard case .dictionary(let fileDict) = entry,
                      case .integer(let fileLen)? = fileDict["length"],
                      fileLen >= 0,
                      case .list(let pathParts)? = fileDict["path"],
                      !pathParts.isEmpty else {
                    throw TorrentValidationError.invalidFileEntry
                }
                for part in pathParts {
                    guard case .bytes(let partData) = part,
                          let segment = String(data: partData, encoding: .utf8) else {
                        throw TorrentValidationError.invalidFileEntry
                    }
                    try validateSafePathComponent(segment)
                }
                let (nextSum, overflow) = sum.addingReportingOverflow(fileLen)
                if overflow {
                    throw TorrentValidationError.invalidFileEntry
                }
                sum = nextSum
            }
            totalLength = sum
            fileCount = filesList.count
            isMultiFile = true
        } else {
            throw TorrentValidationError.missingRequiredInfoField("length or files")
        }

        guard case .bytes(let piecesData)? = infoDict["pieces"] else {
            throw TorrentValidationError.missingRequiredInfoField("pieces")
        }
        guard !piecesData.isEmpty && piecesData.count % 20 == 0 else {
            throw TorrentValidationError.invalidPiecesLength
        }
        let pieceCount = piecesData.count / 20

        var trackers: [URL] = []
        var seenTrackers: Set<String> = []
        if case .bytes(let announceBytes)? = rootDict["announce"],
           let raw = String(data: announceBytes, encoding: .utf8),
           let url = validateTrackerURLString(raw),
           seenTrackers.insert(url.absoluteString).inserted {
            trackers.append(url)
        }
        if case .list(let tiers)? = rootDict["announce-list"] {
            for tier in tiers {
                guard case .list(let tierEntries) = tier else { continue }
                for item in tierEntries {
                    guard case .bytes(let rawBytes) = item,
                          let raw = String(data: rawBytes, encoding: .utf8),
                          let url = validateTrackerURLString(raw),
                          seenTrackers.insert(url.absoluteString).inserted else { continue }
                    trackers.append(url)
                }
            }
        }

        let isPrivate: Bool
        if case .integer(let priv)? = infoDict["private"] {
            isPrivate = priv == 1
        } else {
            isPrivate = false
        }

        return ValidatedTorrentMetadata(
            fileURL: fileURL,
            name: name,
            pieceLength: pieceLength,
            pieceCount: pieceCount,
            totalLength: totalLength,
            fileCount: fileCount,
            isMultiFile: isMultiFile,
            trackers: trackers,
            isPrivate: isPrivate
        )
    }

    // MARK: - Private Helpers

    private static func parseExactTopic(_ value: String) throws -> TorrentInfoHash? {
        let lower = value.lowercased()
        if lower.hasPrefix("urn:btih:") {
            let hashPart = String(lower.dropFirst("urn:btih:".count))
            if hashPart.count == 40, isHexString(hashPart) {
                return .v1(hashPart)
            }
            if hashPart.count == 32, let decodedHex = decodeBase32ToHex(hashPart) {
                return .v1(decodedHex)
            }
            throw TorrentValidationError.invalidInfoHash(value)
        }
        if lower.hasPrefix("urn:btmh:1220") {
            let hashPart = String(lower.dropFirst("urn:btmh:1220".count))
            if hashPart.count == 64, isHexString(hashPart) {
                return .v2(hashPart)
            }
            throw TorrentValidationError.invalidInfoHash(value)
        }
        if lower.hasPrefix("urn:btmh:") {
            throw TorrentValidationError.invalidInfoHash(value)
        }
        return nil
    }

    private static func isHexString(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }
    }

    /// Decodes a 32-character RFC 4648 Base32 SHA-1 info hash into a 40-character lowercase hex string.
    private static func decodeBase32ToHex(_ input: String) -> String? {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var lookup: [Character: UInt32] = [:]
        for (i, ch) in alphabet.enumerated() {
            lookup[ch] = UInt32(i)
        }

        var buffer: UInt32 = 0
        var bitsLeft = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(20)

        for ch in input.lowercased() {
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                bytes.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func validateTrackerURLString(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedTrackerSchemes.contains(scheme),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private static func validateSafePathComponent(_ name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\\") || name.utf8.contains(0) {
            throw TorrentValidationError.invalidName(name)
        }
    }
}

// MARK: - Minimal Strict Bencode Parser

private enum BencodeValue {
    case integer(Int64)
    case bytes(Data)
    case list([BencodeValue])
    case dictionary([String: BencodeValue])
}

private struct BencodeParser {
    private let bytes: [UInt8]
    private var index: Int = 0
    private let maxDepth = 64

    init(data: Data) {
        self.bytes = Array(data)
    }

    mutating func parseRoot() throws -> BencodeValue {
        let value = try parseValue(depth: 0)
        guard index == bytes.count else {
            throw TorrentValidationError.malformedBencode("trailing bytes after root value")
        }
        return value
    }

    private mutating func parseValue(depth: Int) throws -> BencodeValue {
        guard depth < maxDepth else {
            throw TorrentValidationError.malformedBencode("nesting depth exceeded")
        }
        guard index < bytes.count else {
            throw TorrentValidationError.malformedBencode("unexpected end of input")
        }

        switch bytes[index] {
        case UInt8(ascii: "i"):
            return try parseInteger()
        case UInt8(ascii: "l"):
            return try parseList(depth: depth + 1)
        case UInt8(ascii: "d"):
            return try parseDictionary(depth: depth + 1)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .bytes(try parseByteString())
        default:
            throw TorrentValidationError.malformedBencode("unexpected token byte \(bytes[index]) at offset \(index)")
        }
    }

    private mutating func parseInteger() throws -> BencodeValue {
        index += 1 // consume 'i'
        let start = index
        while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
            index += 1
        }
        guard index < bytes.count else {
            throw TorrentValidationError.malformedBencode("unterminated integer")
        }
        let slice = bytes[start..<index]
        index += 1 // consume 'e'

        guard !slice.isEmpty, let str = String(bytes: slice, encoding: .ascii) else {
            throw TorrentValidationError.malformedBencode("invalid integer encoding")
        }
        if str == "-0" || (str.count > 1 && str.hasPrefix("0")) || (str.count > 2 && str.hasPrefix("-0")) {
            throw TorrentValidationError.malformedBencode("non-canonical integer '\(str)'")
        }
        guard let value = Int64(str) else {
            throw TorrentValidationError.malformedBencode("integer overflow '\(str)'")
        }
        return .integer(value)
    }

    private mutating func parseByteString() throws -> Data {
        let start = index
        while index < bytes.count && bytes[index] != UInt8(ascii: ":") {
            guard bytes[index] >= UInt8(ascii: "0") && bytes[index] <= UInt8(ascii: "9") else {
                throw TorrentValidationError.malformedBencode("invalid byte string length")
            }
            index += 1
        }
        guard index < bytes.count else {
            throw TorrentValidationError.malformedBencode("unterminated byte string length")
        }
        let lenSlice = bytes[start..<index]
        index += 1 // consume ':'

        guard let lenStr = String(bytes: lenSlice, encoding: .ascii),
              let length = Int(lenStr),
              length >= 0,
              index + length <= bytes.count else {
            throw TorrentValidationError.malformedBencode("byte string length out of bounds")
        }
        let payload = Data(bytes[index..<(index + length)])
        index += length
        return payload
    }

    private mutating func parseList(depth: Int) throws -> BencodeValue {
        index += 1 // consume 'l'
        var items: [BencodeValue] = []
        while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
            items.append(try parseValue(depth: depth))
        }
        guard index < bytes.count else {
            throw TorrentValidationError.malformedBencode("unterminated list")
        }
        index += 1 // consume 'e'
        return .list(items)
    }

    private mutating func parseDictionary(depth: Int) throws -> BencodeValue {
        index += 1 // consume 'd'
        var dict: [String: BencodeValue] = [:]
        while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
            let keyData = try parseByteString()
            let key = String(data: keyData, encoding: .utf8) ?? keyData.base64EncodedString()
            let value = try parseValue(depth: depth)
            dict[key] = value
        }
        guard index < bytes.count else {
            throw TorrentValidationError.malformedBencode("unterminated dictionary")
        }
        index += 1 // consume 'e'
        return .dictionary(dict)
    }
}
