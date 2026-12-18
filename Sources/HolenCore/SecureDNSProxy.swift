import Foundation
import Network

/// Brave's and Chrome's "Use secure DNS" for Holen. Some ISPs block sites by answering DNS lookups with
/// their own block server. yt-dlp and URLSession both use the system resolver, so Holen runs this loopback
/// HTTP proxy: it looks each host up over DNS-over-HTTPS and connects to the real address. HTTPS stays
/// end to end inside the CONNECT tunnel, so certificates are checked as usual.
public final class SecureDNSProxy: @unchecked Sendable {
    public static let shared = SecureDNSProxy()
    public static let enabledKey = "useSecureDNS"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private let queue = DispatchQueue(label: "holen.secure-dns")
    private var listener: NWListener?
    private let resolver = DoHResolver()
    private var _port: UInt16?
    private var tunnels = 0
    var tunnelsOpened: Int { queue.sync { tunnels } }

    /// The proxy's port while it runs and the user has secure DNS on.
    public var activePort: UInt16? {
        defaults.bool(forKey: Self.enabledKey) ? queue.sync { _port } : nil
    }

    public func ensureStarted() throws {
        if queue.sync(execute: { listener != nil }) { return }
        try start()
    }

    /// For yt-dlp's `--proxy`.
    public var proxyArgument: String? { activePort.map { "http://127.0.0.1:\($0)" } }

    /// A one-off session for small requests, routed like downloads.
    public func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        apply(to: configuration)
        return URLSession(configuration: configuration)
    }

    /// For Holen's own URLSessions.
    public func apply(to configuration: URLSessionConfiguration) {
        guard let port = activePort else { return }
        // Both schemes: plain HTTP is forwarded as is, HTTPS goes through a CONNECT tunnel.
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: true, kCFNetworkProxiesHTTPProxy: "127.0.0.1", kCFNetworkProxiesHTTPPort: port,
            kCFNetworkProxiesHTTPSEnable: true, kCFNetworkProxiesHTTPSProxy: "127.0.0.1", kCFNetworkProxiesHTTPSPort: port,
        ] as [AnyHashable: Any]
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] client in self?.accept(client) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        queue.sync {
            self.listener = listener
            _port = listener.port?.rawValue
        }
    }

    private func accept(_ client: NWConnection) {
        client.start(queue: queue)
        readHead(client, Data())
    }

    private func readHead(_ client: NWConnection, _ buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            let buffer = buffer + (data ?? Data())
            guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil || buffer.count > 65536 { client.cancel() } else { readHead(client, buffer) }
                return
            }
            let firstLine = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")[0]
            guard let target = Self.target(of: firstLine) else { return reject(client) }
            // A CONNECT's tunnel starts after the head; a plain HTTP request is forwarded as is.
            let pending = target.tunnel ? Data(buffer[headEnd.upperBound...]) : buffer
            Task {
                let address = await resolver.address(of: target.host)
                queue.async { self.connect(client, host: address ?? target.host, port: target.port, tunnel: target.tunnel, pending: pending) }
            }
        }
    }

    private func connect(_ client: NWConnection, host: String, port: UInt16, tunnel: Bool, pending: Data) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return reject(client) }
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        upstream.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                upstream.stateUpdateHandler = nil
                tunnels += 1
                if tunnel { client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .idempotent) }
                if !pending.isEmpty { upstream.send(content: pending, completion: .idempotent) }
                pipe(client, upstream)
                pipe(upstream, client)
            case .failed, .waiting:
                upstream.stateUpdateHandler = nil
                upstream.cancel()
                reject(client)
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    /// Copies one direction, reading again only after the last chunk was sent, so a slow side slows the other.
    private func pipe(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, done, error in
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil { from.cancel(); to.cancel() } else if !done && error == nil { self.pipe(from, to) }
                })
            }
            if done || error != nil {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in to.cancel() })
                from.cancel()
            }
        }
    }

    private func reject(_ client: NWConnection) {
        client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                    completion: .contentProcessed { _ in client.cancel() })
    }

    struct Target: Equatable {
        var host: String
        var port: UInt16
        var tunnel: Bool
    }

    /// `CONNECT host:443 HTTP/1.1` or `GET http://host:8080/path HTTP/1.1`.
    static func target(of requestLine: String) -> Target? {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        if parts[0] == "CONNECT" {
            guard let colon = parts[1].lastIndex(of: ":"), let port = UInt16(parts[1][parts[1].index(after: colon)...]) else { return nil }
            return Target(host: String(parts[1][..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: port, tunnel: true)
        }
        guard let url = URL(string: String(parts[1])), url.scheme == "http", let host = url.host else { return nil }
        return Target(host: host, port: UInt16(url.port ?? 80), tunnel: false)
    }
}

/// Looks names up with Cloudflare's DNS-over-HTTPS JSON API, addressed by IP so the lookup itself
/// can't be redirected. Nil means "use the system resolver".
actor DoHResolver {
    private static let endpoints = ["https://1.1.1.1/dns-query", "https://1.0.0.1/dns-query"]
    private var cache: [String: (address: String, expires: Date)] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        return URLSession(configuration: configuration)
    }()

    func address(of host: String) async -> String? {
        if IPv4Address(host) != nil || IPv6Address(host) != nil || host == "localhost" { return host }
        if let hit = cache[host], hit.expires > Date() { return hit.address }
        for endpoint in Self.endpoints {
            for type in ["A", "AAAA"] {
                guard let answer = await lookup(host, type: type, endpoint: endpoint) else { continue }
                cache[host] = (answer.address, Date().addingTimeInterval(max(60, answer.ttl)))
                return answer.address
            }
        }
        return nil
    }

    private struct Response: Decodable {
        struct Answer: Decodable { var type: Int; var data: String; var TTL: Double? }
        var Answer: [Answer]?
    }

    private func lookup(_ host: String, type: String, endpoint: String) async -> (address: String, ttl: Double)? {
        var components = URLComponents(string: endpoint)!
        components.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: type)]
        var request = URLRequest(url: components.url!)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await session.data(for: request),
              let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        let wanted = type == "A" ? 1 : 28
        return response.Answer?.first { $0.type == wanted }.map { ($0.data, $0.TTL ?? 300) }
    }
}
