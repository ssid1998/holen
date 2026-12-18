import Darwin
import Foundation

public struct CandidateInspection: Equatable, Sendable {
    public let fingerprint: FileFingerprint
    public let isPartialName: Bool
}

public enum SkipReason: String, Error, Equatable, Sendable {
    case notDirectChild
    case missing
    case hiddenDotfile
    case symlink
    case directoryOrBundle
    case finderAlias
    case nonRegularFile
    case emptyFile
    case lockedFile
    case iCloudPlaceholder
    case torrentStaging
}

/// Evaluates scope invariants (direct regular top-level files only; never enters folders or bundles).
public enum ScopeFilter {
    public static let partialExtensions: Set<String> = [
        "crdownload", "download", "part", "tmp", "opdownload", "aria2", "torrentpart",
    ]

    public static func isPartialExtension(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ext = (lower as NSString).pathExtension
        return !ext.isEmpty && partialExtensions.contains(ext)
    }

    public static func hasPartialSibling(for fileURL: URL, fileManager: FileManager = .default) -> Bool {
        let parent = fileURL.deletingLastPathComponent()
        let name = fileURL.lastPathComponent
        for ext in partialExtensions {
            let sibling = parent.appendingPathComponent("\(name).\(ext)")
            if fileManager.fileExists(atPath: sibling.path) {
                return true
            }
        }
        return false
    }

    /// Checks whether `fileURL` is an eligible top-level candidate inside `watchedRoot`.
    /// Returns `nil` when eligible (along with its `FileFingerprint`), or a `SkipReason`.
    public static func inspectCandidate(
        _ fileURL: URL,
        in watchedRoot: URL
    ) -> Result<CandidateInspection, SkipReason> {
        if TorrentStagingGuard.isTorrentStagingPath(fileURL) {
            return .failure(.torrentStaging)
        }

        let canonicalParent = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        let canonicalRoot = watchedRoot.resolvingSymlinksInPath().path
        guard canonicalParent == canonicalRoot else {
            return .failure(.notDirectChild)
        }

        let name = fileURL.lastPathComponent
        if name.isEmpty || name.hasPrefix(".") {
            return .failure(.hiddenDotfile)
        }
        if name.lowercased().hasSuffix(".icloud") {
            return .failure(.iCloudPlaceholder)
        }

        let inspected: (fingerprint: FileFingerprint, stat: Darwin.stat)
        do {
            inspected = try FileFingerprint.inspect(fileURL)
        } catch {
            return .failure(.missing)
        }

        let st = inspected.stat
        let mode = st.st_mode & S_IFMT

        if mode == S_IFLNK {
            return .failure(.symlink)
        }
        if mode == S_IFDIR {
            // Includes user subfolders AND directory bundles (.app, .rtfd, .download, .xcodeproj).
            return .failure(.directoryOrBundle)
        }
        if mode != S_IFREG {
            return .failure(.nonRegularFile)
        }

        let immutableFlags = UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
        if (st.st_flags & immutableFlags) != 0 {
            return .failure(.lockedFile)
        }

        // Check Finder Alias and iCloud ubiquity status without following symlinks.
        let keys: Set<URLResourceKey> = [
            .isAliasFileKey,
            .isSymbolicLinkKey,
            .isDirectoryKey,
            .isHiddenKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        if let values = try? fileURL.resourceValues(forKeys: keys) {
            if values.isSymbolicLink == true {
                return .failure(.symlink)
            }
            if values.isDirectory == true {
                return .failure(.directoryOrBundle)
            }
            if values.isAliasFile == true {
                return .failure(.finderAlias)
            }
            if values.isHidden == true {
                return .failure(.hiddenDotfile)
            }
            if values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus != .current {
                return .failure(.iCloudPlaceholder)
            }
        }

        if inspected.fingerprint.size <= 0 {
            return .failure(.emptyFile)
        }

        return .success(CandidateInspection(fingerprint: inspected.fingerprint, isPartialName: isPartialExtension(name)))
    }
}
