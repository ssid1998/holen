import Foundation

/// Computes replacement filenames for matched rules / Smart Rename.
/// Only generic names (see `FileUnderstanding.looksLikeGenericName`) are
/// ever renamed; user-named files always keep their original name.
public enum SmartRename {

    public static func datePrefixedFileName(_ fileName: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return "\(formatter.string(from: date)) \(fileName)"
    }

    /// The filename to use at move time, or nil to keep the original name.
    public static func destinationFileName(for url: URL, style: RuleRenameStyle, date: Date, aiTitle: String?) -> String? {
        guard style != .keepOriginalName,
              FileUnderstanding.looksLikeGenericName(url.lastPathComponent) else { return nil }
        switch style {
        case .keepOriginalName:
            return nil
        case .datePrefix:
            return datePrefixedFileName(url.lastPathComponent, at: date)
        case .smartTitleForGenericNames:
            guard let aiTitle, !aiTitle.isEmpty else { return nil }
            let stem = (url.lastPathComponent as NSString).deletingPathExtension
            guard aiTitle.caseInsensitiveCompare(stem) != .orderedSame else { return nil }
            let ext = url.pathExtension
            return ext.isEmpty ? aiTitle : "\(aiTitle).\(ext)"
        }
    }
}
