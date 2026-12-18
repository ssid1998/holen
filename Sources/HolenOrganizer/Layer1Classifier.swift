import Foundation
import HolenCore

/// File-kind predicate for a custom rule (Binky Wave 4).
public enum RuleFileKind: String, Codable, CaseIterable, Sendable {
    case any, images, video, audio, archives, pdf, documents
    public var title: String {
        switch self {
        case .any: "Any kind"
        case .images: "Images"
        case .video: "Video"
        case .audio: "Audio"
        case .archives: "Archives"
        case .pdf: "PDF"
        case .documents: "Documents"
        }
    }
}

/// Content predicate for a custom rule, judged from the filename plus a
/// bounded text snippet (never the whole file).
public enum RuleContentMatch: String, Codable, CaseIterable, Sendable {
    case any, readableText, receiptOrInvoice, screenshot
    public var title: String {
        switch self {
        case .any: "Any content"
        case .readableText: "Has readable text"
        case .receiptOrInvoice: "Looks like receipt / invoice"
        case .screenshot: "Looks like a screenshot"
        }
    }
}

/// What happens to the filename when a rule (or Smart Rename) moves a file.
public enum RuleRenameStyle: String, Codable, CaseIterable, Sendable {
    case keepOriginalName, datePrefix, smartTitleForGenericNames
    public var title: String {
        switch self {
        case .keepOriginalName: "Keep original name"
        case .datePrefix: "Prefix with date (yyyy-MM-dd)"
        case .smartTitleForGenericNames: "Smart AI title for generic names"
        }
    }
}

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
    public var fileKind: RuleFileKind
    public var filenameContains: String?
    public var contentMatch: RuleContentMatch
    public var minimumFileSizeBytes: Int64?
    public var maximumFileSizeBytes: Int64?
    public var tagsToApply: [String]
    public var renameStyle: RuleRenameStyle

    public init(
        id: UUID = UUID(),
        name: String,
        destinationFolder: String,
        tag: String? = nil,
        sourceDomain: String? = nil,
        sourceApp: String? = nil,
        filenamePattern: String? = nil,
        fileExtension: String? = nil,
        isEnabled: Bool = true,
        fileKind: RuleFileKind = .any,
        filenameContains: String? = nil,
        contentMatch: RuleContentMatch = .any,
        minimumFileSizeBytes: Int64? = nil,
        maximumFileSizeBytes: Int64? = nil,
        tagsToApply: [String] = [],
        renameStyle: RuleRenameStyle = .keepOriginalName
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
        self.fileKind = fileKind
        self.filenameContains = filenameContains
        self.contentMatch = contentMatch
        self.minimumFileSizeBytes = minimumFileSizeBytes
        self.maximumFileSizeBytes = maximumFileSizeBytes
        self.tagsToApply = tagsToApply
        self.renameStyle = renameStyle
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, destinationFolder, tag, sourceDomain, sourceApp, filenamePattern, fileExtension, isEnabled
        case fileKind, filenameContains, contentMatch, minimumFileSizeBytes, maximumFileSizeBytes, tagsToApply, renameStyle
    }

    /// Backwards-compatible decoding: rule files saved before Wave 4 lack
    /// the new keys and load with neutral defaults (.any/.keepOriginalName).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        destinationFolder = try container.decodeIfPresent(String.self, forKey: .destinationFolder) ?? ""
        tag = try container.decodeIfPresent(String.self, forKey: .tag)
        sourceDomain = try container.decodeIfPresent(String.self, forKey: .sourceDomain)
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        filenamePattern = try container.decodeIfPresent(String.self, forKey: .filenamePattern)
        fileExtension = try container.decodeIfPresent(String.self, forKey: .fileExtension)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        fileKind = try container.decodeIfPresent(RuleFileKind.self, forKey: .fileKind) ?? .any
        filenameContains = try container.decodeIfPresent(String.self, forKey: .filenameContains)
        contentMatch = try container.decodeIfPresent(RuleContentMatch.self, forKey: .contentMatch) ?? .any
        minimumFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .minimumFileSizeBytes)
        maximumFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .maximumFileSizeBytes)
        tagsToApply = try container.decodeIfPresent([String].self, forKey: .tagsToApply) ?? []
        renameStyle = try container.decodeIfPresent(RuleRenameStyle.self, forKey: .renameStyle) ?? .keepOriginalName
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(destinationFolder, forKey: .destinationFolder)
        try container.encodeIfPresent(tag, forKey: .tag)
        try container.encodeIfPresent(sourceDomain, forKey: .sourceDomain)
        try container.encodeIfPresent(sourceApp, forKey: .sourceApp)
        try container.encodeIfPresent(filenamePattern, forKey: .filenamePattern)
        try container.encodeIfPresent(fileExtension, forKey: .fileExtension)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(fileKind, forKey: .fileKind)
        try container.encodeIfPresent(filenameContains, forKey: .filenameContains)
        try container.encode(contentMatch, forKey: .contentMatch)
        try container.encodeIfPresent(minimumFileSizeBytes, forKey: .minimumFileSizeBytes)
        try container.encodeIfPresent(maximumFileSizeBytes, forKey: .maximumFileSizeBytes)
        try container.encode(tagsToApply, forKey: .tagsToApply)
        try container.encode(renameStyle, forKey: .renameStyle)
    }
}

public extension ClassificationRule {
    /// One-line plain-English summary for the Rules list, e.g.
    /// "PDF · .pdf · from stripe.com → Invoices".
    var summaryLine: String {
        var parts: [String] = []
        if fileKind != .any { parts.append(fileKind.title) }
        if let ext = fileExtension?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")), !ext.isEmpty {
            parts.append(".\(ext.lowercased())")
        }
        if let contains = filenameContains?.trimmingCharacters(in: .whitespacesAndNewlines), !contains.isEmpty {
            parts.append("name contains '\(contains)'")
        }
        if let pattern = filenamePattern?.trimmingCharacters(in: .whitespacesAndNewlines), !pattern.isEmpty {
            parts.append("name matches pattern")
        }
        if let domain = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines), !domain.isEmpty {
            parts.append("from \(domain.lowercased())")
        }
        if contentMatch != .any { parts.append(contentMatch.title.lowercased()) }
        if let min = minimumFileSizeBytes { parts.append("at least \(Self.byteLabel(min))") }
        if let max = maximumFileSizeBytes { parts.append("at most \(Self.byteLabel(max))") }
        let left = parts.isEmpty ? "All files" : parts.joined(separator: " \u{00B7} ")
        return "\(left) \u{2192} \(destinationFolder)"
    }

    private static func byteLabel(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if value >= 1_073_741_824 { return String(format: "%.1f GB", value / 1_073_741_824) }
        if value >= 1_048_576 { return String(format: "%.1f MB", value / 1_048_576) }
        if value >= 1_024 { return String(format: "%.1f KB", value / 1_024) }
        return "\(bytes) bytes"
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
    /// Catch-all for files no specific rule matched (the onboarding
    /// "Others" folder). Only used when the user confirmed that folder.
    case other
}

public struct ClassificationMatch: Equatable, Sendable {
    public let destinationFolder: String
    public let reason: String
    public let source: MatchSource
    public let ruleName: String?
    public let applyTags: [String]
    public let renameStyle: RuleRenameStyle

    public init(destinationFolder: String, reason: String, source: MatchSource, ruleName: String? = nil, applyTags: [String] = [], renameStyle: RuleRenameStyle = .keepOriginalName) {
        self.destinationFolder = destinationFolder
        self.reason = reason
        self.source = source
        self.ruleName = ruleName
        self.applyTags = applyTags
        self.renameStyle = renameStyle
    }

    public var isGenericExtensionOnly: Bool {
        if case .fileExtension = source { return true }
        return false
    }

    /// Plain-language one-liner for Tidy preview and History (Binky whyLine).
    public var whyLine: String {
        switch source {
        case .userRule:
            return ruleName.map { "Matched rule '\($0)'" } ?? "Matched your rule"
        case .sourceDomain(let domain):
            return "Downloaded from \(domain)"
        case .tag(let tag):
            return "Finder tag: \(tag)"
        case .sourceApp(let app):
            return "Downloaded with \(app)"
        case .filenamePattern(let label):
            if label == "Invoice/Receipt" { return "Filename matches invoice" }
            if label == "Screenshot" { return "Filename looks like a screenshot" }
            return "Filename matches \(label.lowercased())"
        case .fileExtension(let ext):
            return "Extension .\(ext) \u{2192} \(destinationFolder)"
        case .ai:
            return "Apple AI suggestion"
        case .other:
            return "No matching rule — goes to \(destinationFolder)"
        }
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
    /// Global opt-in Smart Rename for generic filenames (default OFF);
    /// a matched user rule's own rename style takes precedence.
    public var smartRenameEnabled: Bool

    public init(
        userRules: [ClassificationRule] = [],
        domainFolders: [String: String] = Self.defaultDomainFolders,
        tagFolders: [String: String] = [:],
        sourceAppFolders: [String: String] = [:],
        filenamePatterns: [FilenamePatternRule] = Self.defaultFilenamePatterns,
        extensionFolders: [String: String] = Self.defaultExtensionFolders,
        mediaFoldersEnabled: Bool = false,
        smartRenameEnabled: Bool = false
    ) {
        self.userRules = userRules
        self.domainFolders = domainFolders
        self.tagFolders = tagFolders
        self.sourceAppFolders = sourceAppFolders
        self.filenamePatterns = filenamePatterns
        self.extensionFolders = extensionFolders
        self.mediaFoldersEnabled = mediaFoldersEnabled
        self.smartRenameEnabled = smartRenameEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case userRules, domainFolders, tagFolders, sourceAppFolders, filenamePatterns, extensionFolders, mediaFoldersEnabled, smartRenameEnabled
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
        smartRenameEnabled = try container.decodeIfPresent(Bool.self, forKey: .smartRenameEnabled) ?? false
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
        try container.encode(smartRenameEnabled, forKey: .smartRenameEnabled)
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
        "mp3", "wav", "flac", "aac", "m4a", "ogg", "opus", "wma", "aiff", "aif",
    ]

    /// Video endings for the Video file-kind predicate (.ts stays Code,
    /// matching the extension-map override, so it is excluded here).
    public static let videoKindExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "3gp", "mpg", "mpeg",
    ]

    public static func kindMatches(_ kind: RuleFileKind, extension ext: String) -> Bool {
        let e = ext.lowercased()
        switch kind {
        case .any: return true
        case .images: return imageExtensions.contains(e)
        case .video: return videoKindExtensions.contains(e)
        case .audio: return (HolenCore.Category.extensions[.music] ?? []).contains(e)
        case .archives: return (HolenCore.Category.extensions[.compressed] ?? []).contains(e)
        case .pdf: return e == "pdf"
        case .documents: return e == "md" || (HolenCore.Category.extensions[.documents] ?? []).contains(e)
        }
    }

    public static func fileKind(forExtension ext: String) -> RuleFileKind? {
        let e = ext.lowercased()
        if e == "pdf" { return .pdf }
        if imageExtensions.contains(e) { return .images }
        if videoKindExtensions.contains(e) { return .video }
        if (HolenCore.Category.extensions[.music] ?? []).contains(e) { return .audio }
        if (HolenCore.Category.extensions[.compressed] ?? []).contains(e) { return .archives }
        if e == "md" || (HolenCore.Category.extensions[.documents] ?? []).contains(e) { return .documents }
        return nil
    }

    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "svg", "tiff", "tif", "bmp", "ico", "raw", "dng"
    ]

    /// Seeds extension rules from `HolenCore.Category.extensions`, plus image extensions.
    public static let defaultExtensionFolders: [String: String] = {
        var map: [String: String] = [:]
        let categoryFolderNames: [HolenCore.Category: String] = [
            .documents: "Documents",
            .compressed: "Archives",
            .programs: "Installers",
            .video: "Video",
            .music: "Audio",
        ]
        for (category, folder) in categoryFolderNames {
            for ext in HolenCore.Category.extensions[category] ?? [] {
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
/// 5. Extension seeded from HolenCore.Category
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

        // Wave 4 predicates need a bounded snippet / size only for rules
        // that ask for them; everything else stays metadata-only.
        let rulesNeedSnippet = configuration.userRules.contains { $0.isEnabled && $0.contentMatch != .any }
        let rulesNeedSize = configuration.userRules.contains { $0.isEnabled && ($0.minimumFileSizeBytes != nil || $0.maximumFileSizeBytes != nil) }
        let contentSnippet = rulesNeedSnippet ? Layer2Classifier.snippet(fileURL) : ""
        let fileSizeBytes: Int64? = rulesNeedSize
            ? ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value)
            : nil

        // 1. User custom rules (first enabled match wins).
        for rule in configuration.userRules where rule.isEnabled {
            guard let folder = sanitizeFolderName(rule.destinationFolder) else { continue }
            if matchesCustomRule(
                rule,
                fileName: fileName,
                fileExt: fileExt,
                domains: resolvedDomains,
                sourceApp: resolvedApp,
                tag: resolvedTag,
                snippet: contentSnippet,
                fileSize: fileSizeBytes
            ) {
                return ClassificationMatch(
                    destinationFolder: folder,
                    reason: "Rule: \(rule.name)",
                    source: .userRule(rule.id),
                    ruleName: rule.name,
                    applyTags: Self.sanitizedTags(rule.tagsToApply),
                    renameStyle: rule.renameStyle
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

        // 5. Extension seeded from HolenCore.Category.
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
        tag: String?,
        snippet: String = "",
        fileSize: Int64? = nil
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

        if rule.fileKind != .any {
            hasCondition = true
            guard Layer1Configuration.kindMatches(rule.fileKind, extension: fileExt) else { return false }
        }
        if let contains = rule.filenameContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !contains.isEmpty {
            hasCondition = true
            guard fileName.lowercased().contains(contains) else { return false }
        }
        if rule.minimumFileSizeBytes != nil || rule.maximumFileSizeBytes != nil {
            hasCondition = true
            guard let fileSize,
                  rule.minimumFileSizeBytes.map({ $0 <= fileSize }) ?? true,
                  rule.maximumFileSizeBytes.map({ fileSize <= $0 }) ?? true else { return false }
        }
        if rule.contentMatch != .any {
            hasCondition = true
            guard contentMatches(rule.contentMatch, fileName: fileName, snippet: snippet) else { return false }
        }

        return hasCondition
    }

    static func sanitizedTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tags {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, tag.count <= 64, !tag.contains("/"), !tag.contains(":"),
                  tag.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  seen.insert(tag.lowercased()).inserted else { continue }
            result.append(tag)
            if result.count == 10 { break }
        }
        return result
    }

    static func contentMatches(_ match: RuleContentMatch, fileName: String, snippet: String) -> Bool {
        switch match {
        case .any:
            return true
        case .readableText:
            return !snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .receiptOrInvoice:
            let haystack = (fileName + " " + snippet).lowercased()
            return ["invoice", "receipt", "faktura", "rechnung", "beleg", "amount due", "total due", "payment due", "bill to"].contains { haystack.contains($0) }
        case .screenshot:
            let haystack = (fileName + " " + snippet).lowercased()
            return ["screenshot", "screen shot", "bildschirmfoto", "screen capture"].contains { haystack.contains($0) }
        }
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
