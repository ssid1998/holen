import Darwin
import Foundation

/// Immutable filesystem snapshot of a file's identity and modification state (inspected via `lstat`).
public struct FileFingerprint: Codable, Equatable, Hashable, Sendable {
    public let volumeID: UInt64
    public let inode: UInt64
    public let size: Int64
    public let mtimeNanoseconds: Int64

    public init(volumeID: UInt64, inode: UInt64, size: Int64, mtimeNanoseconds: Int64) {
        self.volumeID = volumeID
        self.inode = inode
        self.size = size
        self.mtimeNanoseconds = mtimeNanoseconds
    }

    /// Reads file fingerprint without following symlinks (`lstat`).
    public static func inspect(_ url: URL) throws -> (fingerprint: FileFingerprint, stat: Darwin.stat) {
        var st = Darwin.stat()
        if lstat(url.path, &st) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        let mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        let fp = FileFingerprint(
            volumeID: UInt64(st.st_dev),
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeNanoseconds: mtime
        )
        return (fp, st)
    }

    public var modificationDate: Date {
        Date(timeIntervalSince1970: Double(mtimeNanoseconds) / 1_000_000_000.0)
    }

    public static func linkCount(of url: URL) -> UInt16? {
        var st = Darwin.stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt16(st.st_nlink)
    }
}

/// Low-level macOS extended attribute helpers (using `XATTR_NOFOLLOW`).
public enum ExtendedAttributes {
    public static let managedFolderKey = "com.siddhanth.holen.managedFolder"
    public static let quarantineKey = "com.apple.quarantine"
    public static let whereFromsKey = "com.apple.metadata:kMDItemWhereFroms"

    public static func get(_ name: String, at url: URL) -> Data? {
        let path = url.path
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { return nil }
        if size == 0 { return Data() }
        var buffer = Data(count: size)
        let readBytes = buffer.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, size, 0, XATTR_NOFOLLOW)
        }
        guard readBytes >= 0 else { return nil }
        return buffer.prefix(readBytes)
    }

    public static func set(_ name: String, data: Data, at url: URL) throws {
        let result = data.withUnsafeBytes { ptr in
            setxattr(url.path, name, ptr.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }
        if result != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func has(_ name: String, at url: URL) -> Bool {
        getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    public static func markManagedFolder(_ folderURL: URL) throws {
        try set(managedFolderKey, data: Data("1".utf8), at: folderURL)
    }

    public static func isManagedFolder(_ folderURL: URL) -> Bool {
        has(managedFolderKey, at: folderURL)
    }

    /// Parses `com.apple.quarantine` semicolon-delimited attribute (`flags;timestamp;agent;uuid`).
    public static func quarantineAgentName(at url: URL) -> String? {
        guard let data = get(quarantineKey, at: url),
              let raw = String(data: data, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        let agent = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return agent.isEmpty ? nil : agent
    }

    /// Decodes `com.apple.metadata:kMDItemWhereFroms` binary plist into URL strings.
    public static func whereFromURLs(at url: URL) -> [String] {
        guard let data = get(whereFromsKey, at: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let items = plist as? [String] else { return [] }
        return items.filter { !$0.isEmpty }
    }
}
