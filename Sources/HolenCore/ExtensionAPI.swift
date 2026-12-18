import Foundation

public enum IncomingDownload: Sendable {
    case direct(
        url: URL,
        referrer: String?,
        fileName: String?,
        headers: [String: String],
        sourceApp: String? = nil,
        tag: String? = nil
    )
    /// `title` names the file when the address is a bare stream playlist found on a page.
    case media(page: URL, optionID: String, title: String? = nil)
}

public struct FileAnnotationRequest: Equatable, Sendable {
    public let fileURL: URL
    public let sourceApp: String?
    public let sourceURL: String?
    public let tag: String?

    public init(fileURL: URL, sourceApp: String?, sourceURL: String?, tag: String?) {
        self.fileURL = fileURL
        self.sourceApp = sourceApp
        self.sourceURL = sourceURL
        self.tag = tag
    }
}

public enum PathValidationError: Error, Equatable {
    case malformedPath
    case outsideWatchedFolders

    var httpStatus: Int {
        switch self {
        case .malformedPath: 400
        case .outsideWatchedFolders: 403
        }
    }

    var message: String {
        switch self {
        case .malformedPath: "Path is empty or malformed"
        case .outsideWatchedFolders: "Path must resolve to a direct child of a watched folder"
        }
    }
}

public enum WatchedPathValidator {
    /// Resolves `rawPath` (expanding `~` and following symlinks) and enforces that it is a direct child
    /// of one of `watchedRoots`, rejecting path traversal (`..`, symlinks escaping root, `/etc/passwd`).
    public static func resolveDirectChild(
        rawPath: String,
        in watchedRoots: [URL],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<URL, PathValidationError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            return .failure(.malformedPath)
        }

        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            expanded = homeDirectory.path + String(trimmed.dropFirst(1))
        } else {
            expanded = trimmed
        }

        guard expanded.hasPrefix("/") else {
            return .failure(.outsideWatchedFolders)
        }

        let rawURL = URL(fileURLWithPath: expanded)
        let resolvedURL = rawURL.resolvingSymlinksInPath()
        let resolvedParent = resolvedURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        let canonicalRoots = Set(watchedRoots.map { $0.resolvingSymlinksInPath().path })

        guard canonicalRoots.contains(resolvedParent) else {
            return .failure(.outsideWatchedFolders)
        }
        return .success(resolvedURL)
    }
}

/// Routes the extension and `HolenCLI` HTTP bridge requests (AD-17, AD-18, BS-01).
public enum ExtensionAPI {
    public static let maxTagLength = 64

    struct PingResponse: Encodable {
        var app = "Holen"
        var version = "1.0"
        var mediaEnabled: Bool
    }
    struct PairRequest: Decodable {
        var pairingCode: String
        var browserName: String?
        var instanceID: String?
    }
    struct PairResponse: Encodable { var token: String; var mediaEnabled: Bool }
    struct ProbeRequest: Decodable { var pageURL: URL; var cookies: [BrowserCookie]?; var referer: String? }
    struct ProbeResponse: Encodable { var title: String; var options: [MediaOption] }
    struct MediaDownloadRequest: Decodable { var pageURL: URL; var optionID: String; var title: String? }
    struct DownloadRequest: Decodable {
        var url: URL
        var referrer: String?
        var fileName: String?
        var cookies: String?
        var userAgent: String?
        var mime: String?
        var tag: String?
        var sourceApp: String?
    }
    struct AnnotateRequest: Decodable {
        var path: String
        var sourceApp: String?
        var url: String?
        var tag: String?
    }
    struct AnnotateResponse: Encodable {
        var ok = true
        var path: String
        var sourceApp: String?
        var tag: String?
    }
    struct HoldRequest: Decodable {
        var path: String
        var seconds: Double
    }
    struct HoldResponse: Encodable {
        var ok = true
        var path: String
        var seconds: Double
    }
    struct OK: Encodable { var ok = true }

    /// Holen only takes a captured download if a plain GET returns the file. Downloads made by a form POST
    /// or a one-time link fail here, and the extension leaves them with the browser.
    static func verify(_ url: URL, headers: [String: String], browserMime: String?) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let session = SecureDNSProxy.shared.session()
        defer { session.finishTasksAndInvalidate() }
        // bytes(for:) returns once headers arrive, so a server that ignores Range is not read to the end.
        guard let (bytes, response) = try? await session.bytes(for: request), let http = response as? HTTPURLResponse else {
            return "Holen could not reach this URL"
        }
        bytes.task.cancel()
        guard (200..<300).contains(http.statusCode) else { return "Server returned HTTP \(http.statusCode)" }
        if http.mimeType == "text/html", let browserMime, !browserMime.isEmpty, browserMime != "text/html" {
            return "Server returned a web page instead of the file"
        }
        return nil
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

    public static func sanitizeSourceApp(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(64))
    }

    public static func handler(
        for manager: DownloadManager,
        authStore: BridgeAuthStore? = nil,
        watchedRoots: (@Sendable () async -> [URL])? = nil,
        mediaEnabled: @escaping @Sendable () -> Bool = { MediaResolver.isEnabled },
        onAnnotate: (@Sendable (FileAnnotationRequest) async -> Void)? = nil,
        onHold: (@Sendable (URL, TimeInterval) async -> Void)? = nil,
        onRequest: @escaping @MainActor @Sendable (IncomingDownload) -> Void
    ) -> LocalServer.Handler {
        let resolveRoots: @Sendable () async -> [URL] = watchedRoots ?? {
            await MainActor.run { [manager.downloadDirectory] }
        }

        return { request in
            do {
                switch (request.method, request.path) {
                case ("GET", "/v1/ping"):
                    return .json(PingResponse(mediaEnabled: mediaEnabled()))

                case ("POST", "/v1/pair"):
                    guard request.headers[LocalServer.clientHeaderName]?.lowercased() == "extension" else {
                        return .error("Forbidden", status: 403)
                    }
                    guard let authStore else {
                        return .error("Pairing is not configured", status: 503)
                    }
                    let body = try JSONDecoder().decode(PairRequest.self, from: request.body)
                    let browserName = body.browserName ?? request.headers["x-holen-browser"]
                    let instanceID = body.instanceID ?? request.headers["x-holen-instance"]
                    guard let token = authStore.exchangePairingCode(
                        body.pairingCode,
                        origin: request.headers["origin"],
                        browserName: browserName,
                        instanceID: instanceID
                    ) else {
                        return .error("Invalid or expired pairing code", status: 403)
                    }
                    return .json(PairResponse(token: token, mediaEnabled: mediaEnabled()))

                case ("POST", "/v1/media/probe"):
                    guard mediaEnabled() else {
                        return .error("Media downloads are disabled", status: 403)
                    }
                    let body = try JSONDecoder().decode(ProbeRequest.self, from: request.body)
                    try await manager.media.remember(cookies: body.cookies ?? [], for: body.pageURL)
                    await manager.media.remember(referer: body.referer, for: body.pageURL)
                    let catalog = try await manager.media.catalog(for: body.pageURL)
                    return .json(ProbeResponse(title: catalog.info.title, options: catalog.options))

                case ("POST", "/v1/media/download"):
                    guard mediaEnabled() else {
                        return .error("Media downloads are disabled", status: 403)
                    }
                    let body = try JSONDecoder().decode(MediaDownloadRequest.self, from: request.body)
                    await onRequest(.media(page: body.pageURL, optionID: body.optionID, title: body.title))
                    return .json(OK())

                case ("POST", "/v1/download"):
                    let body = try JSONDecoder().decode(DownloadRequest.self, from: request.body)
                    guard ["http", "https"].contains(body.url.scheme?.lowercased()) else {
                        return .error("Only http and https URLs are supported", status: 400)
                    }
                    var headers: [String: String] = [:]
                    if let cookies = body.cookies, !cookies.isEmpty { headers["Cookie"] = cookies }
                    if let agent = body.userAgent, !agent.isEmpty { headers["User-Agent"] = agent }
                    if let referrer = body.referrer, !referrer.isEmpty { headers["Referer"] = referrer }
                    if let problem = await verify(body.url, headers: headers, browserMime: body.mime) {
                        return .error(problem, status: 422)
                    }
                    let sourceApp = sanitizeSourceApp(body.sourceApp)
                    let tag = sanitizeTag(body.tag)
                    await onRequest(.direct(
                        url: body.url,
                        referrer: body.referrer,
                        fileName: body.fileName,
                        headers: headers,
                        sourceApp: sourceApp,
                        tag: tag
                    ))
                    return .json(OK())

                case ("POST", "/v1/files/annotate"):
                    let body = try JSONDecoder().decode(AnnotateRequest.self, from: request.body)
                    let roots = await resolveRoots()
                    let resolvedURL: URL
                    switch WatchedPathValidator.resolveDirectChild(rawPath: body.path, in: roots) {
                    case .success(let url):
                        resolvedURL = url
                    case .failure(let error):
                        return .error(error.message, status: error.httpStatus)
                    }
                    var validatedURLString: String?
                    if let rawURL = body.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
                        guard let parsed = URL(string: rawURL),
                              let scheme = parsed.scheme?.lowercased(),
                              ["http", "https"].contains(scheme),
                              parsed.host != nil else {
                            return .error("Invalid source URL", status: 400)
                        }
                        validatedURLString = parsed.absoluteString
                    }
                    let sourceApp = sanitizeSourceApp(body.sourceApp)
                    let tag = sanitizeTag(body.tag)
                    await onAnnotate?(FileAnnotationRequest(
                        fileURL: resolvedURL,
                        sourceApp: sourceApp,
                        sourceURL: validatedURLString,
                        tag: tag
                    ))
                    return .json(AnnotateResponse(path: resolvedURL.path, sourceApp: sourceApp, tag: tag))

                case ("POST", "/v1/files/hold"):
                    let body = try JSONDecoder().decode(HoldRequest.self, from: request.body)
                    guard body.seconds.isFinite, body.seconds > 0, body.seconds <= 604_800 else {
                        return .error("Hold duration must be between 1 and 604800 seconds", status: 400)
                    }
                    let roots = await resolveRoots()
                    let resolvedURL: URL
                    switch WatchedPathValidator.resolveDirectChild(rawPath: body.path, in: roots) {
                    case .success(let url):
                        resolvedURL = url
                    case .failure(let error):
                        return .error(error.message, status: error.httpStatus)
                    }
                    await onHold?(resolvedURL, body.seconds)
                    return .json(HoldResponse(path: resolvedURL.path, seconds: body.seconds))

                default:
                    return .error("Not found", status: 404)
                }
            } catch let error as DecodingError {
                return .error("Bad request: \(error)", status: 400)
            } catch {
                return .error(error.localizedDescription, status: 502)
            }
        }
    }
}
