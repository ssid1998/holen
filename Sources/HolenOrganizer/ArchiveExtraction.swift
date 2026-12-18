import Foundation

/// Opt-in archive expansion with system tools (no bundled decompressors),
/// hardened against zip-slip: every entry name is validated before
/// extraction, and every extracted path is verified to stay inside the
/// destination afterwards (which also catches escaping symlinks).
public enum ArchiveExtractor: Sendable {

    public enum ExtractionError: Error, Equatable {
        case unsupportedFormat(String)
        case unsafeEntry(String)
        case processFailed(String, Int32)
    }

    public static let supportedExtensions: Set<String> = ["zip", "tar", "tgz", "gz", "bz2", "xz"]

    public static func isSupportedArchive(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// True when an archive entry would escape the destination folder:
    /// absolute paths, leading `~`, or any `..` component (with either
    /// slash direction treated as a separator).
    public static func isUnsafeEntryName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") { return true }
        let parts = trimmed.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
        return parts.contains("..")
    }

    /// Collision-safe sibling folder for an archive's contents, e.g.
    /// `Downloads/report.zip` -> `Downloads/report` (or `report 2`, ...).
    public static func destinationFolderURL(for archive: URL) -> URL {
        let folder = archive.deletingLastPathComponent()
        var stem = archive.deletingPathExtension().lastPathComponent
        if stem.lowercased().hasSuffix(".tar") { stem = String(stem.dropLast(4)) }
        if stem.isEmpty { stem = "Archive" }
        var candidate = folder.appendingPathComponent(stem, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(stem) \(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    /// Extracts `source` into a fresh collision-safe folder next to it.
    /// The source is only moved to Trash after a fully successful,
    /// verified extraction, and only when `moveSourceToTrash` is set.
    @discardableResult
    public static func extractArchive(_ source: URL, moveSourceToTrash: Bool) throws -> URL {
        let destination = destinationFolderURL(for: source)
        try extract(source: source, destinationDirectory: destination)
        if moveSourceToTrash {
            try FileManager.default.trashItem(at: source, resultingItemURL: nil)
        }
        return destination
    }

    public static func extract(source: URL, destinationDirectory: URL) throws {
        guard isSupportedArchive(source) else {
            throw ExtractionError.unsupportedFormat(source.pathExtension.lowercased())
        }
        let fm = FileManager.default
        let names = try entryNames(for: source)
        for name in names where isUnsafeEntryName(name) {
            throw ExtractionError.unsafeEntry(name)
        }
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        try runExtractor(for: source, to: destinationDirectory)

        let destPath = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        var offender: URL?
        if let enumerator = fm.enumerator(at: destinationDirectory, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let url as URL in enumerator {
                let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
                if resolved != destPath && !resolved.hasPrefix(destPath + "/") {
                    offender = url
                    break
                }
            }
        }
        if let offender {
            try? fm.removeItem(at: destinationDirectory)
            throw ExtractionError.unsafeEntry(offender.lastPathComponent)
        }
    }

    private static func entryNames(for source: URL) throws -> [String] {
        let ext = source.pathExtension.lowercased()
        let tool: String
        let args: [String]
        if ext == "zip" {
            tool = "/usr/bin/unzip"
            args = ["-Z1", source.path]
        } else {
            tool = "/usr/bin/tar"
            args = ["-tf", source.path]
        }
        let output = try runOutput(tool: tool, arguments: args)
        return output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private static func runExtractor(for source: URL, to destinationDirectory: URL) throws {
        let ext = source.pathExtension.lowercased()
        let process = Process()
        if ext == "zip" {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", source.path, destinationDirectory.path]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            var args = ["-xf", source.path, "-C", destinationDirectory.path]
            switch ext {
            case "tgz", "gz": args.insert("-z", at: 1)
            case "bz2": args.insert("-j", at: 1)
            case "xz": args.insert("-J", at: 1)
            default: break
            }
            process.arguments = args
        }
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ExtractionError.processFailed(process.executableURL?.lastPathComponent ?? "extract", process.terminationStatus)
        }
    }

    private static func runOutput(tool: String, arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ExtractionError.processFailed(URL(fileURLWithPath: tool).lastPathComponent, process.terminationStatus)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
