import Foundation

/// Draft-rule creation for reviewed files, adapted from Binky's
/// `SortRule.draftFromReviewFile` (MIT, Testament Made, LLC).
public enum ReviewTriage {

    /// Starter fields for a reusable rule when the user picks a destination
    /// for an unmatched file in Tidy review: same ending, same origin site
    /// when known, so the next similar download sorts itself.
    public static func draftRule(fileName: String, sourceDomain: String?, destinationFolder: String) -> ClassificationRule {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let domain = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanDomain = (domain?.isEmpty == false) ? domain : nil
        let destination = Layer1Classifier.sanitizeFolderName(destinationFolder) ?? "Documents"
        let name: String
        if ext.isEmpty {
            name = cleanDomain.map { "Reviewed files from \($0)" } ?? "Reviewed files"
        } else if let cleanDomain {
            name = "\(ext.uppercased()) from \(cleanDomain)"
        } else {
            name = "\(ext.uppercased()) files"
        }
        return ClassificationRule(
            name: name,
            destinationFolder: destination,
            sourceDomain: cleanDomain,
            fileExtension: ext.isEmpty ? nil : ext,
            fileKind: Layer1Configuration.fileKind(forExtension: ext) ?? .any
        )
    }

    /// Where the default extension map would put this file, for the
    /// "Suggested:" hint in review triage. nil when no mapping exists.
    public static func extensionSuggestion(fileName: String, configuration: Layer1Configuration = .default) -> String? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return configuration.extensionFolders[ext]
    }
}
