import Foundation
import HolenCore

/// Strict exclusion guard ensuring active or incomplete BitTorrent payloads are never
/// scanned, moved, or recorded in `UndoJournal` until 100% verified handoff.
public enum TorrentStagingGuard {
    public static let hiddenStagingDirectoryName = TorrentStagingPaths.hiddenStagingDirectoryName
    public static let appSupportStagingDirectoryName = TorrentStagingPaths.appSupportStagingDirectoryName
    public static let partialExtension = TorrentStagingPaths.partialMarkerExtension

    /// Returns `true` if `url` is inside `.holen-torrents-staging`, `TorrentsStaging`,
    /// or any explicitly registered torrent staging root.
    public static func isTorrentStagingPath(
        _ url: URL,
        additionalStagingRoots: Set<String> = []
    ) -> Bool {
        let rawComponents = url.standardizedFileURL.pathComponents
        if containsStagingDirectoryComponent(rawComponents) {
            return true
        }

        let canonicalURL = canonicalPathURL(url)
        if containsStagingDirectoryComponent(canonicalURL.pathComponents) {
            return true
        }

        let candidatePath = canonicalURL.path
        for root in additionalStagingRoots where !root.isEmpty {
            let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
            if candidatePath == normalizedRoot || candidatePath.hasPrefix(normalizedRoot + "/") {
                return true
            }
        }
        return false
    }

    /// Returns `true` if `fileName` ends with the `.torrentpart` marker extension (case-insensitive).
    public static func isTorrentPartialName(_ fileName: String) -> Bool {
        (fileName as NSString).pathExtension.lowercased() == partialExtension
    }

    /// Returns `true` if a `<fileName>.torrentpart` sibling exists alongside `fileURL`.
    public static func hasTorrentPartialSibling(
        for fileURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let sibling = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(fileURL.lastPathComponent).\(partialExtension)")
        return fileManager.fileExists(atPath: sibling.path)
    }

    /// Comprehensive check combining staging directories, `.torrentpart` markers, and `.torrentpart` siblings.
    public static func isExcludedFromOrganization(
        _ url: URL,
        additionalStagingRoots: Set<String> = [],
        fileManager: FileManager = .default
    ) -> Bool {
        if isTorrentStagingPath(url, additionalStagingRoots: additionalStagingRoots) {
            return true
        }
        if isTorrentPartialName(url.lastPathComponent) {
            return true
        }
        if hasTorrentPartialSibling(for: url, fileManager: fileManager) {
            return true
        }
        return false
    }

    private static func containsStagingDirectoryComponent(_ components: [String]) -> Bool {
        for component in components {
            let lower = component.lowercased()
            if lower == hiddenStagingDirectoryName.lowercased() ||
                lower == appSupportStagingDirectoryName.lowercased() {
                return true
            }
        }
        return false
    }

    private static func canonicalPathURL(_ url: URL) -> URL {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent)
    }
}
