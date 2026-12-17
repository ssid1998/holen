import Foundation

#if canImport(FoundationModels)
import FoundationModels

@available(macOS 26.0, *)
@Generable
private struct GeneratedRuleDraft {
    @Guide(description: "Short rule name, two to four words.")
    var name: String
    @Guide(description: "Destination folder name only, no path separators, like Invoices.")
    var destinationFolder: String
    @Guide(description: "Download origin domain like stripe.com, empty when the phrase names no site.")
    var sourceDomain: String
    @Guide(description: "Text the filename should contain, empty when the phrase does not say.")
    var filenameContains: String
    @Guide(description: "File extension without a dot, like pdf, empty when not specified.")
    var fileExtension: String
    var fileKind: FileKind
    var contentMatch: ContentKind

    @Generable
    enum FileKind {
        case any, images, video, audio, archives, pdf, documents
    }

    @Generable
    enum ContentKind {
        case any, readableText, receiptOrInvoice, screenshot
    }
}
#endif

/// Natural language -> custom rule, adapted from Binky's `RuleSynthesizer`
/// (MIT, Testament Made, LLC; see THIRD_PARTY_NOTICES.md). On macOS 26+ the
/// on-device Foundation Model drafts the rule when the caller allows it;
/// the offline heuristic parser is the fallback everywhere else.
public enum RuleSynthesizer {

    public static func synthesize(from phrase: String, knownFolders: [String] = [], useModel: Bool = false) async -> ClassificationRule {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return heuristicRule(from: trimmed, knownFolders: knownFolders) }
        if useModel, let modelRule = await synthesizeWithModel(phrase: trimmed, knownFolders: knownFolders) {
            return modelRule
        }
        return heuristicRule(from: trimmed, knownFolders: knownFolders)
    }

    /// Deterministic offline parser. Handles phrases like
    /// "PDFs from stripe.com to Invoices", "receipts to Finance",
    /// "photos with 'cat' in the name to Images", "zip files over 100 MB to Archives".
    public static func heuristicRule(from phrase: String, knownFolders: [String] = []) -> ClassificationRule {
        let lower = phrase.lowercased()
        var head = lower
        var destination = "Documents"
        if let destRange = lower.range(of: " to ", options: .backwards) {            head = String(lower[..<destRange.lowerBound])
            let tail = String(lower[destRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            destination = destinationName(from: tail, knownFolders: knownFolders)
        }
        let domain = extractDomain(from: head) ?? extractDomain(from: lower)
        var kind: RuleFileKind = .any
        var ext: String? = nil
        if head.contains("pdf") || lower.contains("pdf") {
            kind = .pdf
            ext = "pdf"
        } else if containsAny(head, ["photo", "image", "picture", "screenshot"]) {
            kind = .images
        } else if containsAny(head, ["video", "movie", "clip"]) {
            kind = .video
        } else if containsAny(head, ["song", "music", "audio"]) {
            kind = .audio
        } else if containsAny(head, ["zip", "archive", "compressed"]) {
            kind = .archives
            if head.contains("zip") { ext = "zip" }
        } else if containsAny(head, ["document", "docs"]) {
            kind = .documents
        }
        var content: RuleContentMatch = .any
        if lower.contains("receipt") || lower.contains("invoice") || lower.contains("faktura") {
            content = .receiptOrInvoice
            if kind == .any {
                kind = .pdf
                ext = "pdf"
            }
        }
        if lower.contains("screenshot") || lower.contains("screen shot") {
            content = .screenshot
            if kind == .any { kind = .images }
        }
        let containsText = extractContains(from: phrase)
        let sizes = extractSizes(from: lower)
        let name = ruleName(kind: kind, domain: domain, containsText: containsText)
        return ClassificationRule(
            name: name,
            destinationFolder: destination,
            sourceDomain: domain,
            fileExtension: ext,
            fileKind: kind,
            filenameContains: containsText,
            contentMatch: content,
            minimumFileSizeBytes: sizes.min,
            maximumFileSizeBytes: sizes.max
        )
    }

    private static func destinationName(from tail: String, knownFolders: [String]) -> String {
        var candidate = tail.trimmingCharacters(in: .whitespaces)
        if candidate.hasSuffix(" folder") {
            candidate = String(candidate.dropLast(" folder".count))
        }
        if candidate.contains("/") {
            candidate = String(candidate.split(separator: "/").last ?? "")
        }
        candidate = candidate.trimmingCharacters(in: .whitespaces)
        if let known = knownFolders.first(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
            return known
        }
        guard let folder = Layer1Classifier.sanitizeFolderName(candidate) else { return "Documents" }
        return folder.prefix(1).uppercased() + String(folder.dropFirst())
    }

    private static func extractDomain(from text: String) -> String? {
        let pattern = #"([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+(com|org|net|io|co|edu|gov|ai|dev|app|me|info)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        var domain = String(text[range]).lowercased()
        if domain.hasPrefix("www.") { domain = String(domain.dropFirst(4)) }
        return domain
    }

    private static func extractContains(from phrase: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: #""([^"]+)""#),
           let match = regex.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)),
           match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: phrase) {
            let quoted = String(phrase[range]).trimmingCharacters(in: .whitespaces)
            return quoted.isEmpty ? nil : quoted
        }
        if let range = phrase.lowercased().range(of: "containing ") {
            let tail = String(phrase[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            let word = tail.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "," }).first.map(String.init)
            return word.flatMap { $0.isEmpty ? nil : $0 }
        }
        return nil
    }

    private static func extractSizes(from lower: String) -> (min: Int64?, max: Int64?) {
        func value(_ pattern: String) -> Int64? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
                  match.numberOfRanges > 2,
                  let valueRange = Range(match.range(at: 1), in: lower),
                  let unitRange = Range(match.range(at: 2), in: lower),
                  let amount = Double(lower[valueRange]) else { return nil }
            let multiplier: Double = switch lower[unitRange] {
            case "gb": 1_073_741_824
            case "mb": 1_048_576
            default: 1_024
            }
            return Int64(amount * multiplier)
        }
        let min = value(#"(?:larger than|bigger than|over|at least|above)\s+(\d+(?:\.\d+)?)\s*(kb|mb|gb)"#)
        let max = value(#"(?:smaller than|under|less than|below|at most|up to)\s+(\d+(?:\.\d+)?)\s*(kb|mb|gb)"#)
        return (min, max)
    }

    private static func containsAny(_ text: String, _ words: [String]) -> Bool {
        words.contains { text.contains($0) }
    }

    private static func ruleName(kind: RuleFileKind, domain: String?, containsText: String?) -> String {
        if let containsText, !containsText.isEmpty, kind == .any, domain == nil {
            return "Names containing '\(containsText)'"
        }
        let label = switch kind {
        case .pdf: "PDFs"
        case .images: "Images"
        case .video: "Videos"
        case .audio: "Audio"
        case .archives: "Archives"
        case .documents: "Documents"
        case .any: "Files"
        }
        return domain.map { "\(label) from \($0)" } ?? label
    }

    private static func synthesizeWithModel(phrase: String, knownFolders: [String]) async -> ClassificationRule? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), SystemLanguageModel.default.availability == .available else { return nil }
        let instructions = """
        Turn the user's phrase into one download sorting rule.
        Leave fields empty or any when the phrase does not mention them.
        Destination is a single folder name with no path separators.
        """
        do {
            let session = LanguageModelSession(instructions: instructions)
            let out = try await session.respond(to: phrase, generating: GeneratedRuleDraft.self).content
            let wanted = out.destinationFolder.trimmingCharacters(in: .whitespaces)
            let known = knownFolders.first { $0.caseInsensitiveCompare(wanted) == .orderedSame }
            guard let destination = known ?? Layer1Classifier.sanitizeFolderName(wanted) else { return nil }
            var domain = out.sourceDomain.trimmingCharacters(in: .whitespaces).lowercased()
            if domain.hasPrefix("*.") { domain = String(domain.dropFirst(2)) }
            if domain.hasPrefix("www.") { domain = String(domain.dropFirst(4)) }
            let kind: RuleFileKind = switch out.fileKind {
            case .any: .any
            case .images: .images
            case .video: .video
            case .audio: .audio
            case .archives: .archives
            case .pdf: .pdf
            case .documents: .documents
            }
            let content: RuleContentMatch = switch out.contentMatch {
            case .any: .any
            case .readableText: .readableText
            case .receiptOrInvoice: .receiptOrInvoice
            case .screenshot: .screenshot
            }
            let extText = out.fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
            let containsText = out.filenameContains.trimmingCharacters(in: .whitespaces)
            let name = out.name.trimmingCharacters(in: .whitespaces)
            return ClassificationRule(
                name: name.isEmpty ? "From phrase" : name,
                destinationFolder: destination,
                sourceDomain: domain.isEmpty ? nil : domain,
                fileExtension: extText.isEmpty ? nil : extText,
                fileKind: kind,
                filenameContains: containsText.isEmpty ? nil : containsText,
                contentMatch: content
            )
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}
