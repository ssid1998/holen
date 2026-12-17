import Foundation

/// 1-click name suggestion for the Save As popup. Pure heuristics from
/// the page title, URL path, and source host: instant, on-device, and
/// only ever offered when the current name looks generic. The caller
/// must never apply it without an explicit user click.
public enum NameRecommendation {

    private static let fillerTokens: Set<String> = [
        "download", "downloads", "file", "document", "docs", "image", "images",
        "photo", "photos", "picture", "img", "scan", "screenshot", "screen",
        "untitled", "new", "final", "copy", "index", "home", "page",
    ]

    public static func suggestedFileName(originalFileName: String, sourceURL: URL?, pageTitle: String?) -> String? {
        guard FileUnderstanding.looksLikeGenericName(originalFileName) else { return nil }
        let ext = (originalFileName as NSString).pathExtension.lowercased()
        guard let stem = humanized(pageTitle)
            ?? meaningfulPathStem(sourceURL)
            ?? hostBrand(sourceURL) else { return nil }
        let candidate = ext.isEmpty ? stem : "\(stem).\(ext)"
        guard candidate.caseInsensitiveCompare(originalFileName) != .orderedSame,
              !FileUnderstanding.looksLikeGenericName(candidate) else { return nil }
        let cleaned = FileUnderstanding.sanitizedFilenameComponent(candidate)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Title-cased words from free text, dropping filler words and pure
    /// numbers; capped at six words so suggestions stay short.
    static func humanized(_ text: String?) -> String? {
        guard let text else { return nil }
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .filter { !fillerTokens.contains($0.lowercased()) }
            .filter { !$0.allSatisfy(\.isNumber) }
        guard !words.isEmpty else { return nil }
        let cleaned = words.prefix(6).map { word in
            word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }.joined(separator: " ")
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func meaningfulPathStem(_ url: URL?) -> String? {
        guard let url else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }
        for segment in segments.reversed() {
            let stem = segment.replacingOccurrences(of: "%20", with: " ")
            let withoutExt = (stem as NSString).deletingPathExtension
            if let cleaned = humanized(withoutExt), !FileUnderstanding.looksLikeGenericName(withoutExt + ".bin") || cleaned != stem {
                // humanized() already dropped filler-only segments.
                if !fillerTokens.contains(withoutExt.lowercased()) { return cleaned }
            }
            if let cleaned = humanized(stem), !fillerTokens.contains(stem.lowercased()) { return cleaned }
        }
        return nil
    }

    /// First meaningful host label, capitalized: `stripe.com` -> `Stripe`.
    static func hostBrand(_ url: URL?) -> String? {
        guard let host = url?.host(), !host.isEmpty else { return nil }
        let labels = host.split(separator: ".").map(String.init)
        let significant = labels.first { label in
            let lower = label.lowercased()
            return lower != "www" && lower.count >= 3 && !fillerTokens.contains(lower)
        }
        guard let brand = significant else { return nil }
        return brand.prefix(1).uppercased() + brand.dropFirst().lowercased()
    }
}
