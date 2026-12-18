import Foundation

/// The subset of `yt-dlp -J` output Holen reads.
public struct MediaInfo: Decodable, Sendable {
    public struct Format: Decodable, Sendable {
        public var format_id: String
        public var url: URL?
        public var ext: String?
        public var vcodec: String?
        public var acodec: String?
        public var height: Int?
        public var fps: Double?
        public var tbr: Double?
        public var audio_channels: Int?
        public var filesize: Int64?
        public var filesize_approx: Int64?
        public var `protocol`: String?
        public var http_headers: [String: String]?
        public var has_drm: Bool?

        var size: Int64? { filesize ?? filesize_approx }
        var isHTTP: Bool { url != nil && (`protocol` == nil || `protocol` == "https" || `protocol` == "http") }
        var hasVideo: Bool { vcodec != "none" }
        var hasAudio: Bool { acodec != "none" }
        var isAVC: Bool { vcodec?.hasPrefix("avc1") == true }
        var isStream: Bool { url != nil && !isHTTP }
    }

    public var title: String
    public var duration: Double?
    /// DRM-protected formats are dropped at decode time: no one can download them.
    public var formats: [Format]

    enum CodingKeys: String, CodingKey { case title, duration, formats, entries, format_id, url, ext, http_headers }

    /// Playlist entries can be bare links without formats; those are skipped.
    private struct Entry: Decodable {
        let info: MediaInfo?
        init(from decoder: Decoder) throws { info = try? MediaInfo(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A page with several videos comes back as a playlist; the first video is the one the page leads with.
        if let entries = try c.decodeIfPresent([Entry].self, forKey: .entries), let first = entries.lazy.compactMap(\.info).first {
            self = first
            return
        }
        title = (try? c.decode(String.self, forKey: .title)) ?? "video"
        duration = try? c.decode(Double.self, forKey: .duration)
        if let formats = try c.decodeIfPresent([Format].self, forKey: .formats), !formats.isEmpty {
            self.formats = formats.filter { $0.has_drm != true }
        } else {
            // Single-format extractors put the one format at the top level.
            formats = [try Format(from: decoder)]
        }
    }
}

public struct MediaOption: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var detail: String
}

/// Turns yt-dlp's format list into the short quality menu the extension shows,
/// and an option id back into the parts to download.
public struct MediaCatalog: Sendable {
    public let info: MediaInfo
    public let canTranscodeContainers: Bool

    public init(info: MediaInfo, canTranscodeContainers: Bool) {
        self.info = info
        self.canTranscodeContainers = canTranscodeContainers
    }

    private var http: [MediaInfo.Format] { info.formats.filter(\.isHTTP) }

    private var bestM4A: MediaInfo.Format? {
        http.filter { !$0.hasVideo && $0.ext == "m4a" && !$0.format_id.hasSuffix("-drc") }
            .max { (($0.audio_channels ?? 2) <= 2 ? 1 : 0, $0.tbr ?? 0) < (($1.audio_channels ?? 2) <= 2 ? 1 : 0, $1.tbr ?? 0) }
    }

    /// One option per resolution, best first, then audio.
    public var options: [MediaOption] {
        var byHeight: [Int: (rank: Int, formats: [MediaInfo.Format])] = [:]
        func consider(_ height: Int, _ rank: Int, _ formats: [MediaInfo.Format]) {
            if let current = byHeight[height], current.rank >= rank { return }
            byHeight[height] = (rank, formats)
        }
        let audio = bestM4A
        for f in http where f.hasVideo {
            let height = f.height ?? 0
            let fpsBonus = (f.fps ?? 0) > 30 ? 1 : 0
            if f.hasAudio {
                if f.ext == "mp4" || f.ext == nil || !canTranscodeContainers {
                    consider(height, 10 + fpsBonus, [f])
                }
            } else if let audio {
                if f.isAVC && f.ext == "mp4" {
                    consider(height, 20 + fpsBonus, [f, audio])
                } else if canTranscodeContainers {
                    consider(height, 5 + fpsBonus, [f, audio])
                }
            }
        }
        // Streamed formats (HLS, DASH) are downloaded by yt-dlp itself, so they only fill heights
        // that no plain HTTPS format covers. A separate audio stream needs ffmpeg to merge.
        let streamAudio = info.formats.filter { $0.isStream && !$0.hasVideo && $0.hasAudio }.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) }
        for f in info.formats where f.isStream && f.hasVideo {
            let height = f.height ?? 0
            if f.hasAudio {
                consider(height, 2, [f])
            } else if let streamAudio, canTranscodeContainers {
                consider(height, 1, [f, streamAudio])
            }
        }
        var result = byHeight.sorted { $0.key > $1.key }.map { height, entry in
            MediaOption(id: (entry.formats[0].isStream ? Self.streamPrefix : "") + entry.formats.map(\.format_id).joined(separator: "+"),
                        label: Self.label(for: entry.formats[0], height: height),
                        detail: Self.sizeText(entry.formats, duration: info.duration))
        }
        if let audio {
            result.append(MediaOption(id: audio.format_id, label: "M4A audio", detail: Self.sizeText([audio])))
        }
        return result
    }

    /// Marks an option that yt-dlp downloads itself.
    public static let streamPrefix = "yt:"

    public struct Resolved: Sendable {
        public var fileName: String
        public var parts: [Part]
        /// The yt-dlp format to download when the option is streamed; `parts` is then empty.
        public var streamFormat: String?
    }

    public func resolve(optionID: String) -> Resolved? {
        if optionID.hasPrefix(Self.streamPrefix) {
            let format = String(optionID.dropFirst(Self.streamPrefix.count))
            let ids = format.split(separator: "+").map(String.init)
            guard ids.allSatisfy({ id in info.formats.contains { $0.format_id == id } }) else { return nil }
            return Resolved(fileName: "\(Self.sanitize(info.title)).mp4", parts: [], streamFormat: format)
        }
        let ids = optionID.split(separator: "+").map(String.init)
        let formats = ids.compactMap { id in http.first { $0.format_id == id } }
        guard !formats.isEmpty, formats.count == ids.count else { return nil }
        let ext: String
        if formats.count > 1 || formats[0].hasVideo {
            ext = formats.count > 1 ? "mp4" : (formats[0].ext ?? "mp4")
        } else {
            ext = formats[0].ext ?? "m4a"
        }
        let parts = formats.map { f in
            Part(url: f.url!, headers: f.http_headers ?? [:], totalBytes: f.size, formatID: f.format_id)
        }
        return Resolved(fileName: "\(Self.sanitize(info.title)).\(ext)", parts: parts)
    }

    static func label(for format: MediaInfo.Format, height: Int) -> String {
        guard height > 0 else { return (format.ext ?? "video").uppercased() }
        let name = switch height {
        case 2160...: "4K"
        case 1440..<2160: "1440p"
        default: "\(height)p"
        }
        let fps = (format.fps ?? 0) > 30 ? String(Int(format.fps!.rounded())) : ""
        // QuickTime cannot play VP9 or (on older Macs) AV1, so say which codec the file will have.
        let codec = switch format.vcodec?.prefix(4) {
        case "vp09", "vp9": " · VP9"
        case "av01": " · AV1"
        default: ""
        }
        return "MP4 \(name)\(name.hasSuffix("p") ? fps : (fps.isEmpty ? "" : " \(fps)fps"))\(codec)"
    }

    /// Streams rarely report a size, so one is estimated from bitrate × duration and marked "~".
    static func sizeText(_ formats: [MediaInfo.Format], duration: Double? = nil) -> String {
        let sizes = formats.compactMap { f in f.size ?? f.tbr.flatMap { tbr in duration.map { Int64(tbr * 125 * $0) } } }
        guard sizes.count == formats.count else { return "" }
        let approximate = formats.contains { $0.filesize == nil }
        return (approximate ? "~" : "") + ByteCountFormatter.string(fromByteCount: sizes.reduce(0, +), countStyle: .file)
    }

    public static func sanitize(_ title: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = title.components(separatedBy: banned).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "video" : String(cleaned.prefix(180))
    }
}
