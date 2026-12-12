import CryptoKit
import Darwin
import Foundation

/// Maintains an app-managed unpacked extension at a stable path.
public enum BundledExtension {
    @discardableResult
    public static func sync(from bundle: URL, to installed: URL) throws -> Bool {
        let fm = FileManager.default
        let expected = try fingerprints(in: bundle)
        guard expected["manifest.json"] != nil else { throw CocoaError(.fileReadCorruptFile) }
        let parent = installed.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var info = stat()
        let exists = lstat(installed.path, &info) == 0
        if exists {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CocoaError(.fileWriteFileExists) }
            if try fingerprints(in: installed) == expected { return false }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        // Copy fully before publishing. Both paths are on the same volume, so Chrome
        // never sees a missing directory or a mixture of extension versions.
        let staging = parent.appendingPathComponent(".extension-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let replacement = staging.appendingPathComponent("Browser Extension")
        try fm.copyItem(at: bundle, to: replacement)
        guard try fingerprints(in: replacement) == expected else { throw CocoaError(.fileWriteUnknown) }
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, replacement.path, AT_FDCWD, installed.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    private static func fingerprints(in directory: URL) throws -> [String: SHA256.Digest] {
        let fm = FileManager.default
        var result: [String: SHA256.Digest] = [:]
        func visit(_ folder: URL, prefix: String) throws {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            for child in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) {
                let name = prefix + child.lastPathComponent
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink == false else { throw CocoaError(.fileReadCorruptFile) }
                if values.isDirectory == true {
                    try visit(child, prefix: name + "/")
                } else if values.isRegularFile == true {
                    result[name] = SHA256.hash(data: try Data(contentsOf: child, options: .mappedIfSafe))
                } else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        try visit(directory, prefix: "")
        return result
    }
}
