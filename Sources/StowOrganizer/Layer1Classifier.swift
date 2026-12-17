import Foundation
import MDMCore

public struct ClassificationRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var destinationFolder: String
    public var tag: String?
    public var sourceDomain: String?
    public var sourceApp: String?
    public var filenamePattern: String?
    public var fileExtension: String?
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        destinationFolder: String,
        tag: String? = nil,
        sourceDomain: String? = nil,
        sourceApp: String? = nil,
        filenamePattern: String? = nil,
        fileExtension: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.destinationFolder = destinationFolder
        self.tag = tag
        self.sourceDomain = sourceDomain
        self.sourceApp = sourceApp
        self.filenamePattern = filenamePattern
        self.fileExtension = fileExtension
        self.isEnabled = isEnabled
    }
}

public struct FilenamePatternRule: Codable, Equatable, Sendable {
    public var label: String
    public var pattern: String
    public var destinationFolder: String

    public init(label: String, pattern: String, destinationFolder: String) {
        self.label = label
        self.pattern = pattern
        self.destinationFolder = destinationFolder
    }
}

public enum MatchSource: Equatable, Sendable {
    case userRule(UUID)
    case sourceDomain(String)
    case tag(String)
    case sourceApp(String)
    case filenamePattern(String)
    case fileExtension(String)
    case ai
}

public struct ClassificationMatch: Equatable, Sendable {
    public let destinationFolder: String
    public let reason: String
    public let source: MatchSource

    public var isGenericExtensionOnly: Bool {
        if case .fileExtension = source { return true }
        return false
    }
}

public struct Layer1Configuration: Codable, Equatable, Sendable {
    public var userRules: [ClassificationRule]
    public var domainFolders: [String: String]
    public var tagFolders: [String: String]
    public var sourceAppFolders: [String: String]
    public var filenamePatterns: [FilenamePatternRule]
    public var extensionFolders: [String: String]
    /// Whether Video/Audio count as always-on Tier 1 homes. Mirrors the
    /// Media downloads preference; the organizer refreshes it from
    /// preferences whenever it rebuilds this configuration.
    public var mediaFoldersEnabled: Bool

    public init(
        userRules: [ClassificationRule] = [],
        domainFolders: [String: String] = Self.defaultDomainFolders,
        tagFolders: [String: String] = [:],
        sourceAppFolders: [String: String] = [:],
        filenamePatterns: [FilenamePatternRule] = Self.defaultFilenamePatterns,
        extensionFolders: [String: String] = Self.defaultExtensionFolders,
        mediaFoldersEnabled: Bool = false
    ) {
        self.userRules = userRules
        self.domainFolders = domainFolders
        self.tagFolders = tagFolders
        self.sourceAppFolders = sourceAppFolders
        self.filenamePatterns = filenamePatterns
        self.extensionFolders = extensionFolders
        self.mediaFoldersEnabled = mediaFoldersEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case userRules, domainFolders, tagFolders, sourceAppFolders, filenamePatterns, extensionFolders, mediaFoldersEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userRules = try container.decodeIfPresent([ClassificationRule].self, forKey: .userRules) ?? []
        domainFolders = try container.decodeIfPresent([String: String].self, forKey: .domainFolders) ?? Self.defaultDomainFolders
        tagFolders = try container.decodeIfPresent([String: String].self, forKey: .tagFolders) ?? [:]
        sourceAppFolders = try container.decodeIfPresent([String: String].self, forKey: .sourceAppFolders) ?? [:]
        filenamePatterns = try container.decodeIfPresent([FilenamePatternRule].self, forKey: .filenamePatterns) ?? Self.defaultFilenamePatterns
        extensionFolders = try container.decodeIfPresent([String: String].self, forKey: .extensionFolders) ?? Self.defaultExtensionFolders
        mediaFoldersEnabled = try container.decodeIfPresent(Bool.self, forKey: .mediaFoldersEnabled) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(userRules, forKey: .userRules)
        try container.encode(domainFolders, forKey: .domainFolders)
        try container.encode(tagFolders, forKey: .tagFolders)
        try container.encode(sourceAppFolders, forKey: .sourceAppFolders)
        try container.encode(filenamePatterns, forKey: .filenamePatterns)
        try container.encode(extensionFolders, forKey: .extensionFolders)
        try container.encode(mediaFoldersEnabled, forKey: .mediaFoldersEnabled)
    }

    public static let `default` = Layer1Configuration()

    public static let defaultDomainFolders: [String: String] = [
        "arxiv.org": "Research",
        "scholar.google.com": "Research",
        "figma.com": "Design",
        "stripe.com": "Finance",
        "github.com": "Code",
        "gitlab.com": "Code",
    ]

    public static let defaultFilenamePatterns: [FilenamePatternRule] = [
        FilenamePatternRule(
            label: "Invoice/Receipt",
            pattern: "(?:^|[^a-z0-9])(invoice|receipt|bill|faktura|statement|rechnung|beleg)(?:[^a-z0-9]|$)",
            destinationFolder: "Invoices"
        ),
        FilenamePatternRule(
            label: "Screenshot",
            pattern: "(?:^|[^a-z0-9])(screenshot|screen[ _-]?shot|bildschirmfoto)(?:[^a-z0-9]|$)",
            destinationFolder: "Screenshots"
        ),
    ]

    /// Tier 1 by-type homes: always valid destinations for new arrivals,
    /// even when the user only confirmed subject folders in onboarding.
    public static let tier1BaseFolderNames = ["Documents", "Images", "Archives", "Installers"]
    public static let tier1MediaFolderNames = ["Video", "Audio"]

    public static func tier1FolderNames(mediaEnabled: Bool) -> [String] {
        tier1BaseFolderNames + (mediaEnabled ? tier1MediaFolderNames : [])
    }

    /// Installer package endings. For these, the file ending is stronger
    /// evidence than a source-site hint, so a release DMG downloaded from
    /// github.com lands in Installers rather than Code.
    public static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg"]

    /// Video/audio endings that must stay put in the watched folder while
    /// Media downloads are off — never filed by type and never sent to the
    /// Layer 2 AI to guess at (an explicit user rule still wins).
    public static let mediaFileExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "webm", "m4v",
        "mp3", "wav", "flac", "aac", "m4a", "ogg",
    ]

    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "svg", "tiff", "tif", "bmp", "ico", "raw", "dng"
    ]

    /// Seeds extension rules from `MDMCore.Category.extensions`, plus image extensions.
    public static let defaultExtensionFolders: [String: String] = {
        var map: [String: String] = [:]
        let categoryFolderNames: [MDMCore.Category: String] = [
            .documents: "Documents",
            .compressed: "Archives",
            .programs: "Installers",
            .video: "Video",
            .music: "Audio",
        ]
        for (category, folder) in categoryFolderNames {
            for ext in MDMCore.Category.extensions[category] ?? [] {
                map[ext.lowercased()] = folder
            }
        }
        for ext in imageExtensions {
            map[ext.lowercased()] = "Images"
        }
        map["md"] = "Documents"
        for ext in ["py", "swift", "js", "ts", "json", "ipynb"] {
            map[ext] = "Code"
        }
        for ext in ["gguf", "safetensors", "onnx"] {
            map[ext] = "Models"
        }
        return map
    }()
}

/// Pure, offline, deterministic Layer 1 classifier (SL-01, AD-14).
/// Precedence:
/// 1. User custom rules
/// 2. Source domain (kMDItemWhereFroms / extension URL)
/// 3. Tag / Source App
/// 4. Filename pattern
/// 5. Extension seeded from MDMCore.Category
/// 6. No match -> nil (leaves file in place)
public enum Layer1Classifier {
    public static func classify(
        fileURL: URL,
        metadata: SourceMetadata? = nil,
        configuration: Layer1Configuration = .default
    ) -> ClassificationMatch? {
        let fileName = fileURL.lastPathComponent
        let fileExt = fileURL.pathExtension.lowercased()

        let resolvedDomains: [String] = {
            var list: [String] = []
            if let primary = metadata?.primaryDomain { list.append(primary.lowercased()) }
            for rawURL in metadata?.sourceURLs ?? [] {
                if let host = SourceAppNormalizer.extractDomain(from: rawURL), !list.contains(host) {
                    list.append(host)
                }
            }
            for rawURL in ExtendedAttributes.whereFromURLs(at: fileURL) {
                if let host = SourceAppNormalizer.extractDomain(from: rawURL), !list.contains(host) {
                    list.append(host)
                }
            }
            return list
        }()

        let resolvedApp = SourceAppNormalizer.normalize(
            metadata?.sourceApp ?? ExtendedAttributes.quarantineAgentName(at: fileURL)
        )
        let resolvedTag = SourceAppNormalizer.sanitizeTag(metadata?.tag)

        // 1. User custom rules (first enabled match wins).
        for rule in configuration.userRules where rule.isEnabled {
            guard let folder = sanitizeFolderName(rule.destinationFolder) else { continue }
            if matchesCustomRule(
                rule,
                fileName: fileName,
                fileExt: fileExt,
                domains: resolvedDomains,
                sourceApp: resolvedApp,
                tag: resolvedTag
            ) {
                return ClassificationMatch(
                    destinationFolder: folder,
                    reason: "Rule: \(rule.name)",
                    source: .userRule(rule.id)
                )
            }
        }

        // 1b. Installer packages: the file ending beats a weak source-site
        // hint, so a DMG from github.com is an installer, not code.
        if Layer1Configuration.installerExtensions.contains(fileExt),
           let folderRaw = configuration.extensionFolders[fileExt],
           let folder = sanitizeFolderName(folderRaw),
           folder == "Installers" {
            return ClassificationMatch(
                destinationFolder: folder,
                reason: "Extension .\(fileExt)",
                source: .fileExtension(fileExt)
            )
        }

        // 2. Source domain.
        for domain in resolvedDomains {
            if let matchedDomain = bestDomainMatch(domain: domain, table: configuration.domainFolders),
               let folder = sanitizeFolderName(matchedDomain.folder) {
                return ClassificationMatch(
                    destinationFolder: folder,
                    reason: "Domain: \(matchedDomain.ruleDomain)",
                    source: .sourceDomain(matchedDomain.ruleDomain)
                )
            }
        }

        // 3. Tag or Source App.
        if let resolvedTag {
            if let folderRaw = configuration.tagFolders.first(where: { $0.key.caseInsensitiveCompare(resolvedTag) == .orderedSame })?.value,
               let folder = sanitizeFolderName(folderRaw) {
                return ClassificationMatch(
                    destinationFolder: folder,
                    reason: "Tag: \(resolvedTag)",
                    source: .tag(resolvedTag)
                )
            }
        }
        if let resolvedApp {
            if let folderRaw = configuration.sourceAppFolders.first(where: { $0.key.caseInsensitiveCompare(resolvedApp) == .orderedSame })?.value,
               let folder = sanitizeFolderName(folderRaw) {
                return ClassificationMatch(
                    destinationFolder: folder,
                    reason: "App: \(resolvedApp)",
                    source: .sourceApp(resolvedApp)
                )
            }
        }

        // 4. Filename pattern.
        for rule in configuration.filenamePatterns {
            guard let folder = sanitizeFolderName(rule.destinationFolder),
                  matchesPattern(rule.pattern, in: fileName) else {
                continue
            }
            return ClassificationMatch(
                destinationFolder: folder,
                reason: "Pattern: \(rule.label)",
                source: .filenamePattern(rule.label)
            )
        }

        // 5. Extension seeded from MDMCore.Category.
        if !fileExt.isEmpty,
           let folderRaw = configuration.extensionFolders[fileExt],
           let folder = sanitizeFolderName(folderRaw) {
            return ClassificationMatch(
                destinationFolder: folder,
                reason: "Extension .\(fileExt)",
                source: .fileExtension(fileExt)
            )
        }

        // 6. No match leaves file in place.
        return nil
    }

    // MARK: - Matching Helpers

    private static func matchesCustomRule(
        _ rule: ClassificationRule,
        fileName: String,
        fileExt: String,
        domains: [String],
        sourceApp: String?,
        tag: String?
    ) -> Bool {
        var hasCondition = false

        if let expectedTag = SourceAppNormalizer.sanitizeTag(rule.tag) {
            hasCondition = true
            guard let tag, tag.caseInsensitiveCompare(expectedTag) == .orderedSame else { return false }
        }
        if let expectedDomain = rule.sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expectedDomain.isEmpty {
            hasCondition = true
            let cleanExpected = expectedDomain.hasPrefix("www.") ? String(expectedDomain.dropFirst(4)) : expectedDomain
            guard domains.contains(where: { domainMatches($0, ruleDomain: cleanExpected) }) else { return false }
        }
        if let expectedApp = SourceAppNormalizer.normalize(rule.sourceApp) {
            hasCondition = true
            guard let sourceApp, sourceApp.caseInsensitiveCompare(expectedApp) == .orderedSame else { return false }
        }
        if let pattern = rule.filenamePattern?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pattern.isEmpty {
            hasCondition = true
            guard matchesPattern(pattern, in: fileName) else { return false }
        }
        if let expectedExt = rule.fileExtension?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased(),
           !expectedExt.isEmpty {
            hasCondition = true
            guard fileExt == expectedExt else { return false }
        }

        return hasCondition
    }

    private static func bestDomainMatch(domain: String, table: [String: String]) -> (ruleDomain: String, folder: String)? {
        let normalized = domain.lowercased()
        let matches = table.compactMap { key, folder -> (String, String)? in
            let cleanKey = key.lowercased().hasPrefix("www.") ? String(key.lowercased().dropFirst(4)) : key.lowercased()
            guard domainMatches(normalized, ruleDomain: cleanKey) else { return nil }
            return (cleanKey, folder)
        }
        // Prefer more specific (longer) domain rule on tie.
        return matches.max { $0.0.count < $1.0.count }
    }

    private static func domainMatches(_ candidate: String, ruleDomain: String) -> Bool {
        candidate == ruleDomain || candidate.hasSuffix(".\(ruleDomain)")
    }

    private static func matchesPattern(_ pattern: String, in text: String) -> Bool {
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.firstMatch(in: text, options: [], range: range) != nil
        }
        return text.localizedCaseInsensitiveContains(pattern)
    }

    public static func sanitizeFolderName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(":") else {
            return nil
        }
        return trimmed
    }
}
