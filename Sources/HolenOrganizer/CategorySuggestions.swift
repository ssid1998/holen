import Foundation
import HolenCore

/// Validates untrusted model suggestions before they are presented for user review.
/// This type neither scans files nor creates folders or approves moves.
public enum CategorySuggestions {
    public static let maximumCount = 5

    /// Zero-setup starter pack always offered in onboarding: the Tier 1
    /// by-type homes, pre-ticked so one Continue click works out of the box.
    public static let starterCoreFolders = ["Documents", "Images", "Installers", "Archives"]
    /// Subject folders always offered alongside the core pack; users can
    /// uncheck or rename any of them.
    public static let starterSubjectFolders = ["Invoices", "Research", "Code"]
    /// Cap for the merged onboarding list (core + subjects + discoveries).
    public static let maximumStarterFolders = 9

    static func normalizedKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static let typeTitles: Set<String> = Set(
        HolenCore.Category.allCases
            .filter { $0 != .other }
            .map { normalizedKey($0.title) }
    )

    public static func validated(_ suggestions: [String], limit: Int = maximumCount, allowTypeTitles: Bool = false) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in suggestions {
            guard let name = Layer1Classifier.sanitizeFolderName(raw),
                  !name.hasPrefix("."),
                  name.utf8.count <= 200,
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { continue }
            let key = normalizedKey(name)
            guard (allowTypeTitles || !typeTitles.contains(key)), seen.insert(key).inserted else { continue }
            result.append(name)
            if result.count == limit { break }
        }
        return result
    }
}

/// Single canonical folder list and synced count helper for the unified sidebar `Folders` section.
public enum SidebarFolders {
    /// Display order for the canonical top-level folders so the sidebar mirrors `~/Downloads` 1:1.
    public static let canonicalOrder: [String] = [
        "Documents", "Images", "Screenshots", "Archives", "Installers", "Video", "Music", "Others"
    ]

    public static func visibleCategories(mediaEnabled: Bool) -> [HolenCore.Category] {
        HolenCore.Category.allCases.filter { $0 != .other && (mediaEnabled || ($0 != .video && $0 != .music)) }
    }

    /// Maps a folder name to its matching `HolenCore.Category` when one exists.
    public static func category(forFolderName name: String) -> HolenCore.Category? {
        switch normalizedKey(name) {
        case "documents": return .documents
        case "images": return .images
        case "archives", "compressed": return .compressed
        case "installers": return .programs
        case "video": return .video
        case "music": return .music
        case "others", "other": return .other
        default: return nil
        }
    }

    private static func normalizedKey(_ name: String) -> String {
        CategorySuggestions.normalizedKey(name)
    }

    /// Returns one unified, deduplicated folder list in canonical order.
    /// When the user has approved folders, those exact folders drive the sidebar.
    /// Otherwise, defaults to the visible starter categories (`Documents`, `Images`, `Archives`, `Installers`, plus media if enabled).
    public static func mergedFolders(confirmed: [String], mediaEnabled: Bool) -> [String] {
        var uniqueByKey: [String: String] = [:]
        for raw in confirmed {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizedKey(trimmed)
            // Normalize legacy labels if present in an older list
            let canonicalName: String
            switch key {
            case "compressed": canonicalName = "Archives"
            case "other": canonicalName = "Others"
            default: canonicalName = trimmed
            }
            let canonicalKey = normalizedKey(canonicalName)
            if uniqueByKey[canonicalKey] == nil {
                uniqueByKey[canonicalKey] = canonicalName
            }
        }
        if uniqueByKey.isEmpty {
            for title in visibleCategories(mediaEnabled: mediaEnabled).map(\.title) {
                uniqueByKey[normalizedKey(title)] = title
            }
        }
        var ordered: [String] = []
        var usedKeys = Set<String>()
        for name in canonicalOrder {
            let key = normalizedKey(name)
            if let existing = uniqueByKey[key] {
                ordered.append(existing)
                usedKeys.insert(key)
            }
        }
        let extras = uniqueByKey
            .filter { !usedKeys.contains($0.key) }
            .map(\.value)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        ordered.append(contentsOf: extras)
        return ordered
    }

    /// Computes a single deduplicated item count for `root/<folderName>` combining:
    /// - direct non-hidden files and subfolders on disk (skipping `.DS_Store`, `Icon\r`, dotfiles, and partial files), and
    /// - `downloads` whose destination resolves to `root/<folderName>` (or whose category matches when still at root).
    /// A Holen download already sorted into `root/<folderName>` is counted once, never twice.
    public static func itemCount(
        forFolder folderName: String,
        in root: URL,
        downloads: [Download],
        fileManager: FileManager = .default
    ) -> Int {
        let targetURL = root.appendingPathComponent(folderName, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootCanonical = root.standardizedFileURL.resolvingSymlinksInPath()
        let targetCategory = category(forFolderName: folderName)
        let targetPrefix = targetURL.path + "/"

        var seenNames = Set<String>()

        if let children = try? fileManager.contentsOfDirectory(
            at: targetURL,
            includingPropertiesForKeys: [.isHiddenKey],
            options: [.skipsHiddenFiles]
        ) {
            for child in children {
                let name = child.lastPathComponent
                guard !name.isEmpty,
                      !name.hasPrefix("."),
                      name != "Icon\r",
                      !ScopeFilter.isPartialExtension(name) else { continue }
                seenNames.insert(normalizedKey(name))
            }
        }

        for download in downloads {
            let dlDir = download.directory.standardizedFileURL.resolvingSymlinksInPath()
            let dlPath = download.destination.standardizedFileURL.resolvingSymlinksInPath()
            if dlDir == targetURL {
                seenNames.insert(normalizedKey(download.fileName))
            } else if dlPath.path.hasPrefix(targetPrefix) {
                let relative = String(dlPath.path.dropFirst(targetPrefix.count))
                if let directChild = relative.split(separator: "/", maxSplits: 1).first, !directChild.isEmpty {
                    seenNames.insert(normalizedKey(String(directChild)))
                }
            } else if dlDir == rootCanonical, let targetCategory, download.category == targetCategory {
                seenNames.insert(normalizedKey(download.fileName))
            }
        }

        return seenNames.count
    }

    public static func filtered(_ folders: [String], mediaEnabled: Bool) -> [String] {
        let visibleTypeTitles = Set(
            visibleCategories(mediaEnabled: mediaEnabled).map { CategorySuggestions.normalizedKey($0.title) }
        )
        return Array(
            folders
                .filter { !visibleTypeTitles.contains(CategorySuggestions.normalizedKey($0)) }
                .prefix(CategorySuggestions.maximumCount)
        )
    }

    public static func showsHeader(for folders: [String], mediaEnabled: Bool) -> Bool {
        !filtered(folders, mediaEnabled: mediaEnabled).isEmpty
    }
}

/// Bounded, read-only input for setup. Names are provided only to local models.
struct CategorySample {
    let names: [String]
    let fallback: [String]
    let hasModelFiles: Bool
    let existingFolders: [String: ExclusiveMover.FolderIdentity]

    init(root: URL) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var entries: [(name: String, date: Date, directory: Bool)] = []
        var folders: [String: ExclusiveMover.FolderIdentity] = [:]
        for child in children {
            guard let values = try? child.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink == false, !ScopeFilter.isPartialExtension(child.lastPathComponent) else { continue }
            let name = child.lastPathComponent
            if values.isDirectory == true {
                guard let identity = ExclusiveMover.folderIdentity(child) else { continue }
                folders[name] = identity
            } else if values.isRegularFile != true {
                continue
            }
            entries.append((name, values.contentModificationDate ?? .distantPast, values.isDirectory == true))
        }
        let sample = entries.sorted { ($0.date, $0.name) > ($1.date, $1.name) }.prefix(48)
        names = sample.map { ($0.directory ? "Folder: " : "File: ") + String($0.name.prefix(96)) }
        existingFolders = folders

        var counts: [String: Int] = [:]
        for entry in sample where !entry.directory {
            let pattern = Layer1Configuration.defaultFilenamePatterns.first {
                entry.name.range(of: $0.pattern, options: [.regularExpression, .caseInsensitive]) != nil
            }
            let ext = (entry.name as NSString).pathExtension.lowercased()
            if let folder = pattern?.destinationFolder ?? Layer1Configuration.defaultExtensionFolders[ext] {
                counts[folder, default: 0] += 1
            }
        }
        hasModelFiles = (counts["Models"] ?? 0) > 0
        let ranked = counts.keys.sorted { (-(counts[$0] ?? 0), $0) < (-(counts[$1] ?? 0), $1) }
        fallback = CategorySuggestions.validated(ranked + ["Documents", "Images", "Installers", "Archives", "Video"])
    }
}

public struct CategoryReview: Sendable {
    public let suggestions: [String]
    public let usedModel: Bool
    let root: URL
    let rootID: String
    let existingFolders: [String: ExclusiveMover.FolderIdentity]

    public func isExistingFolder(_ name: String) -> Bool {
        existingIdentity(for: name) != nil
    }

    func existingIdentity(for name: String) -> ExclusiveMover.FolderIdentity? {
        existingFolders[name] ?? existingFolders.first {
            $0.key.caseInsensitiveCompare(name) == .orderedSame
        }?.value
    }
}
