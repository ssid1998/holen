import Darwin
import Foundation
import HolenCore

/// User-selectable action for an existing top-level folder inside a watched root (e.g. `~/Downloads`).
public enum FolderTidyAction: String, Codable, CaseIterable, Sendable {
    /// Moves the whole folder intact into `<MainFolder>/<FolderName>`, keeping its internal structure untouched.
    case moveIntact
    /// Moves eligible direct files inside the folder into matching main folders, removing the outer shell only when empty.
    case unpackContents
    /// Leaves the folder right where it is at the root.
    case keepAtRoot

    public var label: String {
        switch self {
        case .moveIntact: "Move intact"
        case .unpackContents: "Sort contents"
        case .keepAtRoot: "Keep at root"
        }
    }
}

/// Safety classification for a top-level directory entry.
public enum FolderSafetyKind: String, Codable, Sendable, Equatable {
    case userFolder
    case packageBundle
    case gitRepository
    case unsafe
}

/// A top-level existing folder evaluated for Tidy Preview.
public struct FolderTidyItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sourceURL: URL
    public let folderName: String
    public let safetyKind: FolderSafetyKind
    public let fileCount: Int
    public let suggestedDestinationFolder: String
    public let defaultAction: FolderTidyAction
    public var selectedAction: FolderTidyAction
    public let reason: String
    public var isIncluded: Bool
    public let isDumpFolder: Bool
    public let fingerprint: FileFingerprint

    public var destinationDirectory: URL {
        sourceURL.deletingLastPathComponent().appendingPathComponent(suggestedDestinationFolder, isDirectory: true)
    }

    public var isActionLocked: Bool {
        safetyKind != .userFolder
    }
}

/// A hidden, system, symlink, alias, locked, or staging folder skipped automatically.
public struct SkippedFolderItem: Sendable, Equatable, Identifiable {
    public var id: String { sourceURL.path }
    public let sourceURL: URL
    public let reason: String
}

/// Read-only preview plan for existing folders in a watched root.
public struct FolderTidyPlan: Sendable, Equatable {
    public let rootURL: URL
    public let allowedFolders: [String]
    public var items: [FolderTidyItem]
    public let skipped: [SkippedFolderItem]

    public var actionableItems: [FolderTidyItem] {
        items.filter { $0.isIncluded && $0.selectedAction != .keepAtRoot && !$0.isActionLocked }
    }

    /// Existing destination folders that `apply` may write into for the currently included actions.
    public func existingDestinationDirectories(fileManager: FileManager = .default) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        let addIfExisting: (URL) -> Void = { url in
            let std = url.standardizedFileURL
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue else { return }
            if seen.insert(std.path.lowercased()).inserted {
                result.append(std)
            }
        }
        for item in actionableItems {
            switch item.selectedAction {
            case .moveIntact:
                addIfExisting(item.destinationDirectory)
            case .unpackContents:
                for name in allowedFolders {
                    addIfExisting(rootURL.appendingPathComponent(name, isDirectory: true))
                }
                addIfExisting(rootURL.appendingPathComponent("Others", isDirectory: true))
                addIfExisting(rootURL.appendingPathComponent("Other", isDirectory: true))
            case .keepAtRoot:
                continue
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

/// Outcome of applying a `FolderTidyPlan`.
public struct FolderTidyApplyResult: Sendable {
    public let batchID: UUID
    public let movedFolders: [MoveResult]
    public let unpackedFiles: [MoveResult]
    public let removedEmptyFolders: [URL]
    public let keptNonEmptyFolders: [(url: URL, reason: String)]
    public let failures: [(item: String, errorDescription: String)]

    public var totalMoved: Int { movedFolders.count + unpackedFiles.count }
}

/// Plans and safely executes moves of existing user folders and subfolders inside `~/Downloads`.
/// Reuses `ExclusiveMover`, `UndoJournal`, and atomic `renameatx_np(..., RENAME_EXCL)` with collision suffixes.
public enum FolderTidyPlanner {
    /// Extensions treated as atomic macOS packages/bundles — never unpacked and locked to Keep at root by default.
    public static let packageExtensions: Set<String> = [
        "app", "pkg", "rtfd", "xcodeproj", "xcworkspace", "photoslibrary",
        "goodnotes", "download", "bundle", "framework", "plugin", "appex",
        "workflow", "playground", "pages", "numbers", "key", "scptd", "localized",
        "musiclibrary", "tvlibrary", "sparsebundle", "imovielibrary", "fcpbundle",
    ]

    private static let systemSkipNames: Set<String> = [
        "$recycle.bin", "system volume information", "trashes",
    ]

    private static let dumpFolderHints: [String] = [
        "inbox", "unsorted", "untitled folder", "new folder", "misc", "temp", "tmp", "dump", "old downloads",
    ]

    public static func isPackageBundle(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && packageExtensions.contains(ext) { return true }
        if let vals = try? url.resourceValues(forKeys: [.isPackageKey]), vals.isPackage == true {
            return true
        }
        return false
    }

    public static let protectedCanonicalFolderNames: Set<String> = Set(
        (Layer1Configuration.tier1BaseFolderNames
            + Layer1Configuration.tier1MediaFolderNames
            + ["Others", "Other", "Screenshots", "Audio", "Code"])
        .map { CategorySuggestions.normalizedKey($0) }
    )

    public static func isProtectedCanonicalFolderName(_ name: String) -> Bool {
        if protectedCanonicalFolderNames.contains(CategorySuggestions.normalizedKey(name)) {
            return true
        }
        return SidebarFolders.category(forFolderName: name) != nil
    }

    public static func isDumpFolderName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let stripped = lower.replacingOccurrences(of: #"^\d+[_\-\s]*"#, with: "", options: .regularExpression)
        return dumpFolderHints.contains { hint in
            lower == hint || stripped == hint || lower.hasPrefix(hint + " ") || stripped.hasPrefix(hint + " ")
        }
    }

    /// Generates a read-only preview plan for existing top-level folders in `root`.
    /// Never moves or modifies anything on disk.
    public static func plan(
        in root: URL,
        allowedFolders: [String],
        fileManager: FileManager = .default
    ) -> FolderTidyPlan {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let allowedKeys = Set(allowedFolders.map { CategorySuggestions.normalizedKey($0) })
        let fallbackFolder = preferredFolder(matching: ["Others", "Other"], in: allowedFolders)
            ?? "Others"

        let keys: [URLResourceKey] = [
            .isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey, .isHiddenKey, .isPackageKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        guard let children = try? fileManager.contentsOfDirectory(
            at: canonicalRoot,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return FolderTidyPlan(rootURL: canonicalRoot, allowedFolders: allowedFolders, items: [], skipped: [])
        }

        var items: [FolderTidyItem] = []
        var skipped: [SkippedFolderItem] = []

        for child in children.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = child.lastPathComponent
            if TorrentStagingGuard.isTorrentStagingPath(child) {
                skipped.append(SkippedFolderItem(sourceURL: child, reason: "Active torrent staging"))
                continue
            }

            guard let (fp, st) = try? FileFingerprint.inspect(child) else { continue }
            let mode = st.st_mode & S_IFMT

            // Only inspect directories and symlinks-to-directories here; regular files stay with SweepPlanner.
            if mode == S_IFLNK {
                let targetIsDir = (try? child.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if targetIsDir {
                    skipped.append(SkippedFolderItem(sourceURL: child, reason: "Symlink"))
                }
                continue
            }
            guard mode == S_IFDIR else { continue }

            // Never touch hidden/system folders.
            if name.hasPrefix(".") || systemSkipNames.contains(name.lowercased()) {
                skipped.append(SkippedFolderItem(sourceURL: child, reason: "System or hidden folder"))
                continue
            }

            // Never sweep Holen's own canonical/approved top-level folders into themselves or each other,
            // even when a folder is absent from sort-policy.json's categoryTargets.
            if allowedKeys.contains(CategorySuggestions.normalizedKey(name))
                || Self.isProtectedCanonicalFolderName(name) {
                continue
            }

            let immutableFlags = UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
            if (st.st_flags & immutableFlags) != 0 {
                skipped.append(SkippedFolderItem(sourceURL: child, reason: "Locked folder"))
                continue
            }

            if let vals = try? child.resourceValues(forKeys: Set(keys)) {
                if vals.isAliasFile == true {
                    skipped.append(SkippedFolderItem(sourceURL: child, reason: "Finder alias"))
                    continue
                }
                if vals.isHidden == true {
                    skipped.append(SkippedFolderItem(sourceURL: child, reason: "Hidden folder"))
                    continue
                }
                if vals.isUbiquitousItem == true && vals.ubiquitousItemDownloadingStatus != .current {
                    skipped.append(SkippedFolderItem(sourceURL: child, reason: "iCloud placeholder"))
                    continue
                }
            }

            // macOS bundles (.app, .rtfd, .xcodeproj, etc.) are locked to Keep at root and never unpacked.
            if isPackageBundle(child) {
                items.append(FolderTidyItem(
                    id: UUID(),
                    sourceURL: child,
                    folderName: name,
                    safetyKind: .packageBundle,
                    fileCount: 1,
                    suggestedDestinationFolder: fallbackFolder,
                    defaultAction: .keepAtRoot,
                    selectedAction: .keepAtRoot,
                    reason: "App or package bundle (kept at root)",
                    isIncluded: false,
                    isDumpFolder: false,
                    fingerprint: fp
                ))
                continue
            }

            // Git repositories are never dismantled or moved automatically.
            let gitDir = child.appendingPathComponent(".git")
            if fileManager.fileExists(atPath: gitDir.path) {
                items.append(FolderTidyItem(
                    id: UUID(),
                    sourceURL: child,
                    folderName: name,
                    safetyKind: .gitRepository,
                    fileCount: countVisibleDirectEntries(in: child, fileManager: fileManager),
                    suggestedDestinationFolder: fallbackFolder,
                    defaultAction: .keepAtRoot,
                    selectedAction: .keepAtRoot,
                    reason: "Git repository (kept at root)",
                    isIncluded: false,
                    isDumpFolder: false,
                    fingerprint: fp
                ))
                continue
            }

            let fileCount = countVisibleDirectEntries(in: child, fileManager: fileManager)
            let isDump = isDumpFolderName(name)
            let (suggested, reason) = classifyFolder(
                url: child,
                name: name,
                allowedFolders: allowedFolders,
                fallback: fallbackFolder,
                fileManager: fileManager
            )

            items.append(FolderTidyItem(
                id: UUID(),
                sourceURL: child,
                folderName: name,
                safetyKind: .userFolder,
                fileCount: fileCount,
                suggestedDestinationFolder: suggested,
                defaultAction: .moveIntact,
                selectedAction: .moveIntact,
                reason: isDump ? "\(reason) · dump folder (can sort contents)" : reason,
                isIncluded: true,
                isDumpFolder: isDump,
                fingerprint: fp
            ))
        }

        return FolderTidyPlan(rootURL: canonicalRoot, allowedFolders: allowedFolders, items: items, skipped: skipped)
    }

    /// Applies the selected actions in `plan` atomically with `RENAME_EXCL` and full `UndoJournal` logging.
    public static func apply(
        plan: FolderTidyPlan,
        mover: ExclusiveMover,
        journal: UndoJournal,
        batchID: UUID = UUID(),
        fileManager: FileManager = .default
    ) async -> FolderTidyApplyResult {
        var movedFolders: [MoveResult] = []
        var unpackedFiles: [MoveResult] = []
        var removedEmptyFolders: [URL] = []
        var keptNonEmptyFolders: [(url: URL, reason: String)] = []
        var failures: [(item: String, errorDescription: String)] = []

        for item in plan.actionableItems {
            if Task.isCancelled { break }
            switch item.selectedAction {
            case .keepAtRoot:
                continue

            case .moveIntact:
                do {
                    let outcome = try await mover.moveDirectory(
                        from: item.sourceURL,
                        toDirectory: item.destinationDirectory,
                        desiredName: item.folderName,
                        expectedFingerprint: item.fingerprint,
                        batchID: batchID,
                        reason: item.reason,
                        whyLine: "Moved folder intact into \(item.suggestedDestinationFolder)"
                    )
                    switch outcome {
                    case .moved(let result):
                        movedFolders.append(result)
                    case .requiresFolderApproval(let folder):
                        failures.append((item.folderName, "Destination folder \(folder.lastPathComponent) needs approval"))
                    }
                } catch {
                    failures.append((item.folderName, error.localizedDescription))
                }

            case .unpackContents:
                let unpackOutcome = await unpackFolder(
                    item: item,
                    root: plan.rootURL,
                    allowedFolders: plan.allowedFolders,
                    mover: mover,
                    batchID: batchID,
                    fileManager: fileManager
                )
                unpackedFiles.append(contentsOf: unpackOutcome.moved)
                failures.append(contentsOf: unpackOutcome.failures)
                if let removed = unpackOutcome.removedFolder {
                    removedEmptyFolders.append(removed)
                } else if let keptReason = unpackOutcome.keptReason {
                    keptNonEmptyFolders.append((item.sourceURL, keptReason))
                }
            }
        }

        return FolderTidyApplyResult(
            batchID: batchID,
            movedFolders: movedFolders,
            unpackedFiles: unpackedFiles,
            removedEmptyFolders: removedEmptyFolders,
            keptNonEmptyFolders: keptNonEmptyFolders,
            failures: failures
        )
    }

    // MARK: - Private helpers

    private static func unpackFolder(
        item: FolderTidyItem,
        root: URL,
        allowedFolders: [String],
        mover: ExclusiveMover,
        batchID: UUID,
        fileManager: FileManager
    ) async -> (moved: [MoveResult], failures: [(String, String)], removedFolder: URL?, keptReason: String?) {
        var moved: [MoveResult] = []
        var failures: [(String, String)] = []

        // Re-verify folder identity before reading or moving contents.
        guard let (currentFP, st) = try? FileFingerprint.inspect(item.sourceURL),
              (st.st_mode & S_IFMT) == S_IFDIR,
              currentFP.inode == item.fingerprint.inode,
              currentFP.volumeID == item.fingerprint.volumeID else {
            return ([], [(item.folderName, "Folder changed or was replaced before unpack")], nil, "Folder changed before unpack")
        }

        let fallback = preferredFolder(matching: ["Others", "Other"], in: allowedFolders) ?? "Others"
        let children = (try? fileManager.contentsOfDirectory(at: item.sourceURL, includingPropertiesForKeys: nil, options: [])) ?? []

        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            if name == ".DS_Store" || name == "Icon\r" { continue }

            let inspection = ScopeFilter.inspectCandidate(child, in: item.sourceURL)
            guard case .success(let candidate) = inspection, !candidate.isPartialName else {
                // Skip unsafe items, subfolders, bundles, symlinks, partials, hidden files.
                continue
            }

            let targetFolderName = classifyFile(name: name, allowedFolders: allowedFolders) ?? fallback
            let destDir = root.appendingPathComponent(targetFolderName, isDirectory: true)
            do {
                let outcome = try await mover.moveFileFromSubfolder(
                    sourceURL: child,
                    inRoot: root,
                    toDirectory: destDir,
                    batchID: batchID,
                    reason: "Sorted from \(item.folderName)",
                    expectedFingerprint: candidate.fingerprint,
                    whyLine: "Unpacked from \(item.folderName) → \(targetFolderName)"
                )
                switch outcome {
                case .moved(let result):
                    moved.append(result)
                case .requiresFolderApproval(let folder):
                    failures.append((name, "Destination folder \(folder.lastPathComponent) needs approval"))
                }
            } catch {
                failures.append((name, error.localizedDescription))
            }
        }

        // Keep the folder shell in place so Undo still finds the exact original (volumeID, inode).
        let remaining = ((try? fileManager.contentsOfDirectory(at: item.sourceURL, includingPropertiesForKeys: nil, options: [])) ?? [])
            .filter { $0.lastPathComponent != ".DS_Store" }
        if remaining.isEmpty {
            return (moved, failures, nil, "Kept empty folder so Undo can restore its files")
        } else {
            return (moved, failures, nil, "\(remaining.count) skipped item\(remaining.count == 1 ? "" : "s") remained inside")
        }
    }

    private static func countVisibleDirectEntries(in folder: URL, fileManager: FileManager) -> Int {
        guard let children = try? fileManager.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return children.filter { $0.lastPathComponent != "Icon\r" }.count
    }

    private static func classifyFolder(
        url: URL,
        name: String,
        allowedFolders: [String],
        fallback: String,
        fileManager: FileManager
    ) -> (folder: String, reason: String) {
        // 1. Majority vote over direct regular files (bounded sample of 64).
        if let children = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            var counts: [String: Int] = [:]
            var total = 0
            for child in children.prefix(64) {
                guard let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      vals.isRegularFile == true,
                      vals.isSymbolicLink != true else { continue }
                if let target = classifyFile(name: child.lastPathComponent, allowedFolders: allowedFolders) {
                    counts[target, default: 0] += 1
                    total += 1
                }
            }
            if total > 0, let top = counts.max(by: { $0.value < $1.value }) {
                let ratio = Double(top.value) / Double(total)
                if ratio >= 0.6 {
                    let pct = Int((ratio * 100).rounded())
                    return (top.key, "Mostly \(top.key.lowercased()) (\(pct)%)")
                }
            }
        }

        // 2. Folder-name hint fallback.
        let lower = name.lowercased()
        let hints: [(keywords: [String], candidates: [String], label: String)] = [
            (["kurs", "book", "doc", "invoice", "receipt", "cv", "resume", "pdf", "notes", "slides"], ["Documents"], "Matches Documents"),
            (["screenshot", "screen shot", "capture"], ["Screenshots", "Images"], "Matches Screenshots"),
            (["photo", "pic", "image", "img", "wall", "design"], ["Images"], "Matches Images"),
            (["archive", "backup", "zip", "bundle"], ["Archives"], "Matches Archives"),
            (["install", "dmg", "pkg", "setup"], ["Installers"], "Matches Installers"),
            (["video", "movie", "clip", "film"], ["Video"], "Matches Video"),
            (["music", "audio", "song", "podcast"], ["Music"], "Matches Music"),
            (["code", "project", "repo", "src", "dev"], ["Code", "Others"], "Matches folder name"),
        ]
        for hint in hints {
            if hint.keywords.contains(where: { lower.contains($0) }),
               let folder = preferredFolder(matching: hint.candidates, in: allowedFolders) {
                return (folder, hint.label)
            }
        }

        return (fallback, "Mixed or general folder")
    }

    private static func classifyFile(name: String, allowedFolders: [String]) -> String? {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if lower.hasPrefix("screenshot ") || lower.hasPrefix("screen shot ") {
            if let shot = preferredFolder(matching: ["Screenshots"], in: allowedFolders) {
                return shot
            }
        }
        guard !ext.isEmpty else { return nil }
        if let category = HolenCore.Category.extensions.first(where: { $0.value.contains(ext) })?.key {
            let candidates: [String]
            switch category {
            case .compressed: candidates = ["Archives", "Compressed"]
            case .other: candidates = ["Others", "Other"]
            default: candidates = [category.title]
            }
            if let match = preferredFolder(matching: candidates, in: allowedFolders) {
                return match
            }
        }
        if let mapped = Layer1Configuration.defaultExtensionFolders[ext],
           let match = preferredFolder(matching: [mapped], in: allowedFolders) {
            return match
        }
        return nil
    }

    private static func preferredFolder(matching names: [String], in allowed: [String]) -> String? {
        for wanted in names {
            let key = CategorySuggestions.normalizedKey(wanted)
            if let hit = allowed.first(where: { CategorySuggestions.normalizedKey($0) == key }) {
                return hit
            }
        }
        return nil
    }
}
