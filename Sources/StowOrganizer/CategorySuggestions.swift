import Foundation

/// Validates untrusted model suggestions before they are presented for user review.
/// This type neither scans files nor creates folders or approves moves.
public enum CategorySuggestions {
    public static let maximumCount = 5

    public static func validated(_ suggestions: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in suggestions {
            guard let name = Layer1Classifier.sanitizeFolderName(raw),
                  !name.hasPrefix("."),
                  name.utf8.count <= 200,
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { continue }
            let key = name.precomposedStringWithCanonicalMapping.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(name)
            if result.count == maximumCount { break }
        }
        return result
    }
}
