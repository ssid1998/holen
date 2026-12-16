import Foundation

/// A byte range `start...end` of one part, of which the first `received` bytes are on disk.
/// `end` is `Int64.max` while the total size is unknown.
public struct Segment: Codable, Equatable, Sendable {
    public var start: Int64
    public var end: Int64
    public var received: Int64

    public init(start: Int64, end: Int64, received: Int64 = 0) {
        self.start = start
        self.end = end
        self.received = received
    }

    public var next: Int64 { start + received }
    public var remaining: Int64 { end == .max ? .max : max(0, end - next + 1) }
    public var isDone: Bool { remaining == 0 }
}

/// One HTTP resource a download fetches. A plain file has one part.
/// A YouTube video above 360p has two (video and audio) that get muxed at the end.
public struct Part: Codable, Equatable, Sendable {
    public var url: URL
    public var headers: [String: String]
    public var totalBytes: Int64?
    public var acceptsRanges: Bool
    public var segments: [Segment]
    /// For media parts, the yt-dlp format id, so an expired URL can be re-resolved.
    public var formatID: String?

    public init(url: URL, headers: [String: String] = [:], totalBytes: Int64? = nil, formatID: String? = nil) {
        self.url = url
        self.headers = headers
        self.totalBytes = totalBytes
        self.acceptsRanges = false
        self.segments = []
        self.formatID = formatID
    }

    public var receivedBytes: Int64 { segments.reduce(0) { $0 + $1.received } }
    public var isComplete: Bool {
        guard let totalBytes else { return false }
        return receivedBytes >= totalBytes && segments.allSatisfy(\.isDone)
    }

    /// Headers that carry session credentials. They are needed while a
    /// download is active, paused, or failed (resume/retry), but must
    /// never persist on disk after completion. Referer/User-Agent are
    /// kept: they are metadata, not secrets.
    public static let sensitiveHeaderNames: Set<String> = ["cookie", "authorization", "proxy-authorization"]

    public mutating func stripSensitiveHeaders() {
        headers = headers.filter { !Self.sensitiveHeaderNames.contains($0.key.lowercased()) }
    }
}

public enum Source: Codable, Equatable, Sendable {
    case direct(URL, referrer: String?)
    /// A page yt-dlp understands, and the option the user picked from its probe.
    case media(page: URL, optionID: String)

    public var displayURL: URL {
        switch self {
        case .direct(let url, _): url
        case .media(let page, _): page
        }
    }
}

public enum Status: Codable, Equatable, Sendable {
    case queued
    case resolving
    case downloading
    case paused
    case merging
    case completed
    case failed(String)

    public var isFailure: Bool { if case .failed = self { true } else { false } }
    public var isActive: Bool { self == .resolving || self == .downloading || self == .merging }
    public var canStart: Bool {
        switch self {
        case .paused, .failed: true
        default: false
        }
    }
}

public struct Download: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var source: Source
    public var fileName: String
    public var directory: URL
    public var parts: [Part]
    public var status: Status
    public var addedAt: Date
    public var finishedAt: Date?
    /// The "Description" the user typed in the download dialog.
    public var note: String?
    /// A name chosen in the download dialog, kept when a media download resolves its streams.
    public var requestedName: String?
    /// Bytes per second, or nil for no limit.
    public var speedLimit: Int64?
    /// Progress reported by yt-dlp for a streamed download, which has no parts.
    public var streamReceived: Int64?
    public var streamTotal: Int64?
    public var sourceApp: String?
    public var tag: String?

    public init(
        source: Source,
        fileName: String,
        directory: URL,
        parts: [Part] = [],
        sourceApp: String? = nil,
        tag: String? = nil
    ) {
        self.id = UUID()
        self.source = source
        self.fileName = fileName
        self.directory = directory
        self.parts = parts
        self.status = .queued
        self.addedAt = Date()
        self.sourceApp = sourceApp
        self.tag = tag
    }

    /// Drops credential-carrying headers (Cookie/Authorization) from every
    /// part. Call on completion and when scrubbing legacy records on load;
    /// never call while a download may still resume or retry.
    public mutating func stripSensitiveHeaders() {
        for i in parts.indices {
            parts[i].stripSensitiveHeaders()
        }
    }

    public var destination: URL { directory.appendingPathComponent(fileName) }
    public var receivedBytes: Int64 { parts.isEmpty ? streamReceived ?? 0 : parts.reduce(0) { $0 + $1.receivedBytes } }
    /// Nil until every part knows its size.
    public var totalBytes: Int64? {
        if parts.isEmpty { return streamTotal }
        var sum: Int64 = 0
        for part in parts {
            guard let size = part.totalBytes else { return nil }
            sum += size
        }
        return parts.isEmpty ? nil : sum
    }
    public var progress: Double? {
        guard let total = totalBytes, total > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(total))
    }
    public var category: Category { Category(fileName: fileName) }
}

public enum Category: String, CaseIterable, Codable, Sendable {
    case video, music, documents, compressed, programs, images, other

    public static let extensions: [Category: Set<String>] = [
        .images: ["jpg", "jpeg", "png", "gif", "webp", "heic", "tif", "tiff", "svg"],
        .video: ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "3gp", "ts", "mpg", "mpeg"],
        .music: ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "aiff"],
        .documents: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "epub", "pages", "numbers", "key", "csv"],
        .compressed: ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst"],
        .programs: ["dmg", "pkg", "app", "exe", "msi", "iso", "deb", "rpm", "apk", "ipa"],
    ]

    public init(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        self = Self.extensions.first { $0.value.contains(ext) }?.key ?? .other
    }

    public var title: String {
        switch self {
        case .images: "Images"
        case .video: "Video"
        case .music: "Music"
        case .documents: "Documents"
        case .compressed: "Compressed"
        case .programs: "Installers"
        case .other: "Other"
        }
    }

    public var symbol: String {
        switch self {
        case .images: "photo"
        case .video: "film"
        case .music: "music.note"
        case .documents: "doc.text"
        case .compressed: "archivebox"
        case .programs: "shippingbox"
        case .other: "doc"
        }
    }
}
