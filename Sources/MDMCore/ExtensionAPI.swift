import Foundation

/// A download the browser asked for. The app asks the user to confirm it, as IDM does.
public enum IncomingDownload: Sendable {
    case direct(url: URL, referrer: String?, fileName: String?, headers: [String: String])
    /// `title` names the file when the address is a bare stream playlist found on a page.
    case media(page: URL, optionID: String, title: String? = nil)
}

/// Routes the extension's requests (docs/local-api.md) to the download manager.
public enum ExtensionAPI {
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
    }
    struct OK: Encodable { var ok = true }

    /// MDM only takes a captured download if a plain GET returns the file. Downloads made by a form POST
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
            return "MDM could not reach this URL"
        }
        bytes.task.cancel()
        guard (200..<300).contains(http.statusCode) else { return "Server returned HTTP \(http.statusCode)" }
        if http.mimeType == "text/html", let browserMime, !browserMime.isEmpty, browserMime != "text/html" {
            return "Server returned a web page instead of the file"
        }
        return nil
    }

    public static func handler(for manager: DownloadManager, onRequest: @escaping @MainActor @Sendable (IncomingDownload) -> Void) -> LocalServer.Handler {
        { request in
            do {
                switch (request.method, request.path) {
                case ("GET", "/v1/ping"):
                    return .json(["app": "MDM", "version": "1.0"])
                case ("POST", "/v1/media/probe"):
                    let body = try JSONDecoder().decode(ProbeRequest.self, from: request.body)
                    try await manager.media.remember(cookies: body.cookies ?? [], for: body.pageURL)
                    await manager.media.remember(referer: body.referer, for: body.pageURL)
                    let catalog = try await manager.media.catalog(for: body.pageURL)
                    return .json(ProbeResponse(title: catalog.info.title, options: catalog.options))
                case ("POST", "/v1/media/download"):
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
                    await onRequest(.direct(url: body.url, referrer: body.referrer, fileName: body.fileName, headers: headers))
                    return .json(OK())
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
