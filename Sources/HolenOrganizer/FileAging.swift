import Foundation

/// One opt-in aging rule: files in `folder` (directly under a watched
/// root) untouched for `untouchedDays` are archived or trashed.
public struct CategoryAgingRule: Codable, Sendable, Equatable, Hashable {

    public enum Action: String, Codable, Sendable, CaseIterable {
        case archive
        case trash

        public var label: String {
            switch self {
            case .archive: return "Move to Archive"
            case .trash: return "Move to Trash"
            }
        }
    }

    public var folder: String
    public var untouchedDays: Int
    public var action: Action

    public init(folder: String, untouchedDays: Int, action: Action) {
        self.folder = folder
        self.untouchedDays = untouchedDays
        self.action = action
    }

    public static let defaults: [CategoryAgingRule] = [
        CategoryAgingRule(folder: "Installers", untouchedDays: 30, action: .archive),
        CategoryAgingRule(folder: "Archives", untouchedDays: 90, action: .archive),
    ]
}

/// Opt-in file aging. The Trash path NEVER permanently deletes: it only
/// ever calls `trashItem`. The Archive path moves stale files into
/// `<root>/Archive/yyyy-MM/` with collision-safe names.
public enum FileAging: Sendable {

    public struct Candidate: Sendable, Equatable {
        public let url: URL
        public let rule: CategoryAgingRule
        public let lastActivity: Date
    }

    public static func lastActivityDate(for url: URL) -> Date? {
        let keys: Set<URLResourceKey> = [.contentAccessDateKey, .addedToDirectoryDateKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        return [values.contentAccessDate, values.addedToDirectoryDate, values.contentModificationDate].compactMap { $0 }.max()
    }

    public static func isStale(lastActivity: Date, rule: CategoryAgingRule, now: Date) -> Bool {
        guard rule.untouchedDays > 0 else { return false }
        let cutoff = now.addingTimeInterval(-Double(rule.untouchedDays) * 86_400)
        return lastActivity < cutoff
    }

    public static func candidates(in root: URL, rules: [CategoryAgingRule], now: Date = Date()) -> [Candidate] {
        let fm = FileManager.default
        var result: [Candidate] = []
        for rule in rules {
            guard rule.untouchedDays > 0,
                  let folderName = Layer1Classifier.sanitizeFolderName(rule.folder) else { continue }
            let folder = root.appendingPathComponent(folderName, isDirectory: true)
            guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey], options: []) else { continue }
            for url in urls {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                      url.lastPathComponent.first != "." else { continue }
                guard let last = lastActivityDate(for: url), isStale(lastActivity: last, rule: rule, now: now) else { continue }
                result.append(Candidate(url: url, rule: rule, lastActivity: last))
            }
        }
        return result.sorted { $0.lastActivity < $1.lastActivity }
    }

    /// `<root>/Archive/yyyy-MM/<name>`, collision-safe (`name 2`, ...).
    public static func archiveDestination(for url: URL, root: URL, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let monthFolder = root.appendingPathComponent("Archive", isDirectory: true)
            .appendingPathComponent(formatter.string(from: now), isDirectory: true)
        let fm = FileManager.default
        var candidate = monthFolder.appendingPathComponent(url.lastPathComponent)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            candidate = monthFolder.appendingPathComponent(ext.isEmpty ? "\(stem) \(suffix)" : "\(stem) \(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    /// Applies candidates best-effort (per-file failures are skipped) and
    /// returns the URLs that were moved or trashed.
    @discardableResult
    public static func apply(_ candidates: [Candidate], root: URL, now: Date = Date(),
                             trash: (URL) throws -> Void = { url in
                                 try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                             }) -> [URL] {
        let fm = FileManager.default
        var affected: [URL] = []
        for candidate in candidates {
            guard fm.fileExists(atPath: candidate.url.path) else { continue }
            switch candidate.rule.action {
            case .trash:
                do {
                    try trash(candidate.url)
                    affected.append(candidate.url)
                } catch { continue }
            case .archive:
                let destination = archiveDestination(for: candidate.url, root: root, now: now)
                do {
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: candidate.url, to: destination)
                    affected.append(candidate.url)
                } catch { continue }
            }
        }
        return affected
    }
}
