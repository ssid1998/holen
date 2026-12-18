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

/// Filters confirmed Organizer folders against the visible `By Type` sidebar categories.
public enum SidebarFolders {
    public static func visibleCategories(mediaEnabled: Bool) -> [HolenCore.Category] {
        HolenCore.Category.allCases.filter { $0 != .other && (mediaEnabled || ($0 != .video && $0 != .music)) }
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
