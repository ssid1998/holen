import CryptoKit
import Darwin
import Foundation

/// Maintains an app-managed unpacked extension at a stable path.
public enum BundledExtension {
    @discardableResult
    public static func sync(from bundle: URL, to installed: URL, searchExtensionsRoot: URL? = nil) throws -> Bool {
        let fm = FileManager.default
        let expected = try fingerprints(in: bundle)
        guard expected["manifest.json"] != nil else { throw CocoaError(.fileReadCorruptFile) }
        let parent = installed.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var info = stat()
        let exists = lstat(installed.path, &info) == 0
        var changed = true
        if exists {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CocoaError(.fileWriteFileExists) }
            if try fingerprints(in: installed) == expected { changed = false }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        if changed {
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
        }
        // Search (com.officecommun.search) copies an unpacked extension into its own
        // folder at load time and never re-reads the source folder, so the stable copy
        // above going stale there silently kept Search on old code. Keep Search's
        // Holen copy current too, even when the stable copy was already up to date.
        if let searchExtensionsRoot {
            _ = syncSearchCopy(from: bundle, to: searchExtensionsRoot)
        }
        return changed
    }

    /// Updates Search's own copy of the Holen extension, preserving Search's
    /// adaptations: its rewritten manifest (never overwritten here), its shim
    /// files (`search-*.js`, `.search-*`), the `import "/search-shim.js"` line
    /// it prepends to background.js, the shim script tag it injects into
    /// popup.html, and the UTF-8 BOM it writes on content.js. Best-effort:
    /// a missing Search folder or unwritable file is skipped, never thrown.
    /// Returns the number of files written across all Holen copies found.
    @discardableResult
    public static func syncSearchCopy(from bundle: URL, to searchRoot: URL) -> Int {
        var written = 0
        for child in holenExtensionFolders(in: searchRoot) {
            written += syncSearchFolder(from: bundle, to: child)
        }
        return written
    }

    /// Folders under Search's extensions root that are Holen's own
    /// copy (identified by manifest name), for sync and for removal
    /// during uninstall. Other extensions' folders are never matched.
    public static func holenExtensionFolders(in searchRoot: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(at: searchRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return children.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && isHolenExtensionFolder($0)
        }
    }

    /// Removes Holen entries from Search's `installed.json` registry while
    /// preserving every other extension untouched. Best-effort: returns the
    /// number of entries removed and leaves the file alone if nothing matched
    /// or if the file is missing/unreadable.
    @discardableResult
    public static func removeHolenFromSearchRegistry(
        in searchRoot: URL,
        removedFolderIDs: Set<String> = []
    ) -> Int {
        let registryURL = searchRoot.appendingPathComponent("installed.json")
        guard let data = try? Data(contentsOf: registryURL),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return 0
        }
        let kept = entries.filter { entry in
            if let name = entry["name"] as? String, name == "Holen" { return false }
            if let id = entry["id"] as? String, removedFolderIDs.contains(id) { return false }
            return true
        }
        let removedCount = entries.count - kept.count
        guard removedCount > 0,
              let updated = try? JSONSerialization.data(withJSONObject: kept) else {
            return 0
        }
        try? updated.write(to: registryURL, options: [.atomic])
        return removedCount
    }

    private static func isHolenExtensionFolder(_ folder: URL) -> Bool {
        let manifest = folder.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifest),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String else { return false }
        return name == "Holen"
    }

    private static func syncSearchFolder(from bundle: URL, to folder: URL) -> Int {
        let fm = FileManager.default
        var written = 0
        for (relative, source) in bundleFiles(in: bundle) {
            // Search rewrites manifest.json for its shim/permission model; keep its copy.
            if relative == "manifest.json" { continue }
            guard let raw = try? Data(contentsOf: source, options: .mappedIfSafe) else { continue }
            let adapted = adaptForSearch(relative: relative, data: raw)
            let target = folder.appendingPathComponent(relative)
            if let existing = try? Data(contentsOf: target, options: .mappedIfSafe), existing == adapted { continue }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try adapted.write(to: target, options: [.atomic])
                written += 1
            } catch {
                continue
            }
        }
        return written
    }

    private static func bundleFiles(in bundle: URL) -> [(relative: String, url: URL)] {
        let fm = FileManager.default
        var result: [(String, URL)] = []
        func visit(_ folder: URL, prefix: String) {
            guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]) else { return }
            for child in children {
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true else { continue }
                let name = prefix + child.lastPathComponent
                if values.isDirectory == true {
                    visit(child, prefix: name + "/")
                } else if values.isRegularFile == true {
                    result.append((name, child))
                }
            }
        }
        visit(bundle, prefix: "")
        return result
    }

    private static func adaptForSearch(relative: String, data: Data) -> Data {
        switch relative {
        case "background.js":
            let importLine = Data("import \"/search-shim.js\";\n".utf8)
            return data.starts(with: importLine) ? data : importLine + data
        case "content.js":
            let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
            return data.starts(with: bom) ? data : Data(bom) + data
        case "popup.html":
            guard var text = String(data: data, encoding: .utf8), !text.contains("/search-shim.js") else { return data }
            text = text.replacingOccurrences(of: "<head>", with: "<head><script src=\"/search-shim.js\"></script>", options: [], range: text.range(of: "<head>"))
            return Data(text.utf8)
        default:
            return data
        }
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
