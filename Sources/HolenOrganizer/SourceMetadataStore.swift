import Darwin
import Foundation

public struct SourceMetadata: Codable, Equatable, Sendable {
    public var sourceApp: String?
    public var sourceURLs: [String]
    public var primaryDomain: String?
    public var tag: String?
    public var fingerprint: FileFingerprint?
    public var capturedAt: Date

    public init(
        sourceApp: String? = nil,
        sourceURLs: [String] = [],
        primaryDomain: String? = nil,
        tag: String? = nil,
        fingerprint: FileFingerprint? = nil,
        capturedAt: Date = Date()
    ) {
        self.sourceApp = sourceApp
        self.sourceURLs = sourceURLs
        self.primaryDomain = primaryDomain ?? sourceURLs.lazy.compactMap(SourceAppNormalizer.extractDomain).first
        self.tag = tag
        self.fingerprint = fingerprint
        self.capturedAt = capturedAt
    }
}

public enum SourceAppNormalizer {
    public static let maxTagLength = 64

    private static let normalizedAppMap: [String: String] = [
        "google chrome": "Chrome",
        "google chrome helper": "Chrome",
        "com.google.chrome": "Chrome",
        "chrome": "Chrome",
        "brave browser": "Brave",
        "brave browser helper": "Brave",
        "com.brave.browser": "Brave",
        "brave": "Brave",
        "arc": "Arc",
        "company.thebrowser.browser": "Arc",
        "dia": "Dia",
        "safari": "Safari",
        "com.apple.safari": "Safari",
        "search": "Search",
        "com.officecommun.search": "Search",
        "aside": "Aside",
        "asidebrowser": "Aside",
        "at.studio.asidebrowser": "Aside",
        "holen": "Holen",
        "com.siddhanth.holen": "Holen",
        "terminal": "Terminal",
        "iterm2": "Terminal",
        "ghostty": "Terminal",
        "warp": "Terminal",
        "alacritty": "Terminal",
        "kitty": "Terminal",
        "wezterm": "Terminal",
        "curl": "Terminal",
        "wget": "Terminal",
        "python": "Terminal",
        "python3": "Terminal",
        "aria2c": "Terminal",
        "zsh": "Terminal",
        "bash": "Terminal",
        "sh": "Terminal",
    ]

    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if let mapped = normalizedAppMap[lower] {
            return mapped
        }
        return trimmed
    }

    public static func sanitizeTag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxTagLength {
            return cleaned
        }
        return String(cleaned.prefix(maxTagLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func extractDomain(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("www."), host.count > 4 {
            return String(host.dropFirst(4))
        }
        return host
    }

    /// Maps an observed PID holding an open file descriptor to a normalized app name (AD-19).
    public static func resolveProcessName(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(cString: buffer)
        let components = path.split(separator: "/")
        if let appComponent = components.last(where: { $0.hasSuffix(".app") }) {
            let appName = String(appComponent.dropLast(4))
            return normalize(appName)
        }
        let binaryName = URL(fileURLWithPath: path).lastPathComponent
        return normalize(binaryName)
    }
}

/// Persists explicit source/tag annotations (from extension/CLI/DownloadManager) and
/// resolves macOS xattr provenance (`com.apple.quarantine`, `kMDItemWhereFroms`) without Spotlight.
public actor SourceMetadataStore {
    public let storageURL: URL?

    private var byPath: [String: SourceMetadata] = [:]

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL {
            self.byPath = Self.load(from: storageURL)
        }
    }

    @discardableResult
    public func annotate(
        url: URL,
        sourceApp: String? = nil,
        sourceURLs: [String] = [],
        tag: String? = nil,
        fingerprint: FileFingerprint? = nil
    ) -> SourceMetadata {
        let key = Self.canonicalPath(url)
        var existing = byPath[key] ?? SourceMetadata()

        if let normalizedApp = SourceAppNormalizer.normalize(sourceApp) {
            existing.sourceApp = normalizedApp
        }
        if let sanitizedTag = SourceAppNormalizer.sanitizeTag(tag) {
            existing.tag = sanitizedTag
        }
        if !sourceURLs.isEmpty {
            var merged = existing.sourceURLs
            for item in sourceURLs {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !merged.contains(trimmed) {
                    merged.append(trimmed)
                }
            }
            existing.sourceURLs = merged
            existing.primaryDomain = merged.lazy.compactMap(SourceAppNormalizer.extractDomain).first
        }
        if let fingerprint {
            existing.fingerprint = fingerprint
        } else if existing.fingerprint == nil, let (inspected, _) = try? FileFingerprint.inspect(url) {
            existing.fingerprint = inspected
        }
        existing.capturedAt = Date()

        byPath[key] = existing
        save()
        return existing
    }

    public func metadata(for url: URL) -> SourceMetadata? {
        byPath[Self.canonicalPath(url)]
    }

    /// Reads xattrs directly from disk (works even when Spotlight indexing is disabled)
    /// and resolves `sourceApp` per AD-19 without ever guessing `Terminal`.
    @discardableResult
    public func captureFromDisk(url: URL, openPIDs: [pid_t]? = nil, persist: Bool = true) -> SourceMetadata {
        let key = Self.canonicalPath(url)
        let stored = byPath[key]
        let diskWhereFroms = ExtendedAttributes.whereFromURLs(at: url)
        let quarantineAgent = ExtendedAttributes.quarantineAgentName(at: url)
        let fingerprint = (try? FileFingerprint.inspect(url).fingerprint) ?? stored?.fingerprint

        var mergedURLs = stored?.sourceURLs ?? []
        for item in diskWhereFroms where !mergedURLs.contains(item) {
            mergedURLs.append(item)
        }

        // AD-19 resolution order:
        // 1. Explicit annotation from extension/CLI/DownloadManager
        // 2. Live process observed holding the file open
        // 3. Normalized agent name in com.apple.quarantine
        // 4. Nil (never guess)
        var resolvedApp = stored?.sourceApp
        if resolvedApp == nil, let openPIDs {
            for pid in openPIDs {
                if let candidate = SourceAppNormalizer.resolveProcessName(pid: pid) {
                    resolvedApp = candidate
                    break
                }
            }
        }
        if resolvedApp == nil {
            resolvedApp = SourceAppNormalizer.normalize(quarantineAgent)
        }

        let resolved = SourceMetadata(
            sourceApp: resolvedApp,
            sourceURLs: mergedURLs,
            primaryDomain: mergedURLs.lazy.compactMap(SourceAppNormalizer.extractDomain).first,
            tag: stored?.tag,
            fingerprint: fingerprint,
            capturedAt: stored?.capturedAt ?? Date()
        )

        if persist && (resolved.sourceApp != nil || !resolved.sourceURLs.isEmpty || resolved.tag != nil) {
            byPath[key] = resolved
            save()
        }
        return resolved
    }

    public func recordMove(from oldURL: URL, to newURL: URL, fingerprint: FileFingerprint? = nil) {
        let oldKey = Self.canonicalPath(oldURL)
        let newKey = Self.canonicalPath(newURL)
        guard var entry = byPath.removeValue(forKey: oldKey) else { return }
        if let fingerprint {
            entry.fingerprint = fingerprint
        }
        byPath[newKey] = entry
        save()
    }

    public func remove(url: URL) {
        let key = Self.canonicalPath(url)
        if byPath.removeValue(forKey: key) != nil {
            save()
        }
    }

    private func save() {
        guard let storageURL else { return }
        try? FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(byPath) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private static func load(from url: URL) -> [String: SourceMetadata] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: SourceMetadata].self, from: data)) ?? [:]
    }

    private static func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}
