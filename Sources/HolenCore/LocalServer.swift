import Foundation
import Network

/// Loopback-only HTTP bridge (`127.0.0.1`) for the Holen MV3 browser extension and `HolenCLI` (AD-16, AD-17).
/// Refuses CORS preflights (`OPTIONS`), validates `Host` (DNS-rebinding defense), pins the Chromium extension
/// origin, and enforces per-user `0600` bearer tokens / single-use extension pairing tokens.
public final class LocalServer: @unchecked Sendable {
    public static let port: UInt16 = 47832
    public static let clientHeaderName = "x-holen-client"
    public static let defaultPinnedExtensionID = "hhcbngbkcdoheoaeookijgabbcgdgnbp"

    public struct Request: Sendable {
        public var method: String
        public var path: String
        public var headers: [String: String]
        public var body: Data

        public init(method: String, path: String, headers: [String: String], body: Data) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
        }
    }

    public struct Response: Sendable {
        public var status: Int
        public var body: Data

        public init(status: Int, body: Data) {
            self.status = status
            self.body = body
        }

        public static func json(_ value: some Encodable, status: Int = 200) -> Response {
            Response(status: status, body: (try? JSONEncoder().encode(value)) ?? Data())
        }

        public static func error(_ message: String, status: Int) -> Response {
            .json(["error": message], status: status)
        }
    }

    public typealias Handler = @Sendable (Request) async -> Response

    public let configuredPort: UInt16
    public let authStore: BridgeAuthStore?
    public let pinnedExtensionID: String
    public private(set) var boundPort: UInt16

    private let handler: Handler
    private let queue = DispatchQueue(label: "com.siddhanth.holen.localserver")
    private var listener: NWListener?
    private var isStopped = false

    public init(
        port: UInt16 = LocalServer.port,
        authStore: BridgeAuthStore? = nil,
        pinnedExtensionID: String = LocalServer.defaultPinnedExtensionID,
        handler: @escaping Handler
    ) {
        self.configuredPort = port
        self.boundPort = port
        self.authStore = authStore
        self.pinnedExtensionID = pinnedExtensionID
        self.handler = handler
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let endpointPort = NWEndpoint.Port(rawValue: configuredPort) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        let listener = try NWListener(using: parameters)
        isStopped = false
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                if let actual = listener.port?.rawValue, actual != 0 {
                    self.boundPort = actual
                }
            case .failed:
                guard !self.isStopped else { return }
                listener.cancel()
                self.queue.asyncAfter(deadline: .now() + 1) {
                    guard !self.isStopped else { return }
                    try? self.start()
                }
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    /// Starts the server and waits until the loopback socket is bound and ready (useful for ephemeral `port: 0` tests).
    @discardableResult
    public func startAndWait(timeoutSeconds: TimeInterval = 2.0) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let endpointPort = NWEndpoint.Port(rawValue: configuredPort) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        let listener = try NWListener(using: parameters)
        isStopped = false
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let resumeOnce: (Result<UInt16, Error>) -> Void = { result in
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                switch state {
                case .ready:
                    let actual = listener.port?.rawValue ?? self.configuredPort
                    self.boundPort = actual
                    resumeOnce(.success(actual))
                case .failed(let error):
                    listener.cancel()
                    resumeOnce(.failure(error))
                case .cancelled:
                    resumeOnce(.failure(CancellationError()))
                default:
                    break
                }
            }

            self.queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                resumeOnce(.failure(URLError(.timedOut)))
            }

            listener.start(queue: queue)
            self.listener = listener
        }
    }

    public func stop() {
        queue.sync {
            isStopped = true
            listener?.cancel()
            listener = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > 1 << 20 || error != nil { return connection.cancel() }
            if let request = Self.parse(buffer) {
                Task {
                    let response = await self.route(request)
                    self.send(response, on: connection)
                }
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    func route(_ request: Request) async -> Response {
        let activePort = boundPort != 0 ? boundPort : configuredPort
        let pairedOrigins = authStore?.trustedExtensionOrigins() ?? []
        guard Self.isTrusted(
            request,
            port: activePort,
            pinnedExtensionID: pinnedExtensionID,
            pairedOrigins: pairedOrigins
        ) else {
            return .error("Forbidden", status: 403)
        }
        var verifiedToken: String?
        let isPairRequest = request.method == "POST" && request.path == "/v1/pair"
        if let authStore, !isPairRequest {
            guard let token = Self.bearerToken(from: request),
                  authStore.isValidBearerToken(token, clientType: request.headers[Self.clientHeaderName]) else {
                return .error("Unauthorized", status: 401)
            }
            verifiedToken = token
        }
        let response = await handler(request)
        if (200..<300).contains(response.status), !isPairRequest,
           request.headers[Self.clientHeaderName]?.lowercased() == "extension" {
            authStore?.recordExtensionActivity(
                token: verifiedToken,
                origin: request.headers["origin"],
                browserName: request.headers["x-holen-browser"],
                instanceID: request.headers["x-holen-instance"]
            )
        }
        return response
    }

    private func send(_ response: Response, on connection: NWConnection) {
        let reason = [
            200: "OK",
            400: "Bad Request",
            401: "Unauthorized",
            403: "Forbidden",
            404: "Not Found",
            422: "Unprocessable Entity",
            502: "Bad Gateway",
            503: "Service Unavailable",
        ][response.status] ?? "Error"
        let head = "HTTP/1.1 \(response.status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Rejects CORS preflights (`OPTIONS`), non-loopback `Host` headers (DNS rebinding), missing `X-Holen-Client`,
    /// any `Origin` on `cli` requests, web origins (`http://`, `https://`, `file://`, `null`), and unpaired
    /// extension origins on normal routes. Allows `POST /v1/pair` from any syntactically valid
    /// `chrome-extension://` or `safari-web-extension://` origin when `X-Holen-Client == "extension"`.
    public static func isTrusted(
        _ request: Request,
        port: UInt16 = LocalServer.port,
        pinnedExtensionID: String = LocalServer.defaultPinnedExtensionID,
        pairedOrigins: Set<String> = []
    ) -> Bool {
        guard request.method != "OPTIONS",
              let client = request.headers[clientHeaderName]?.lowercased(),
              client == "extension" || client == "cli",
              let host = request.headers["host"]?.lowercased(),
              ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else {
            return false
        }
        if let origin = request.headers["origin"] {
            guard client == "extension",
                  let normalizedOrigin = normalizedExtensionOrigin(origin) else {
                return false
            }
            let pinnedOrigin = "chrome-extension://\(pinnedExtensionID)".lowercased()
            if normalizedOrigin == pinnedOrigin || pairedOrigins.contains(normalizedOrigin) {
                return true
            }
            return request.method == "POST" && request.path == "/v1/pair"
        }
        return true
    }

    /// Validates and normalizes browser extension origins:
    /// - `chrome-extension://<32 lowercase a-p chars>`
    /// - `safari-web-extension://<valid host>` (lowercased)
    public static func normalizedExtensionOrigin(_ rawOrigin: String) -> String? {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains("@"),
              trimmed.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty,
              let host = components.host,
              !host.isEmpty else {
            return nil
        }

        switch scheme {
        case "chrome-extension":
            guard host.count == 32,
                  host.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 112 }) else {
                return nil
            }
            return "chrome-extension://\(host)"

        case "safari-web-extension":
            let normalizedHost = host.lowercased()
            guard normalizedHost.count <= 253,
                  !normalizedHost.hasPrefix("."),
                  !normalizedHost.hasSuffix("."),
                  !normalizedHost.hasPrefix("-"),
                  !normalizedHost.hasSuffix("-"),
                  !normalizedHost.contains(".."),
                  normalizedHost.unicodeScalars.allSatisfy({ scalar in
                      (scalar.value >= 97 && scalar.value <= 122) ||
                      (scalar.value >= 48 && scalar.value <= 57) ||
                      scalar.value == 45 ||
                      scalar.value == 46
                  }) else {
                return nil
            }
            return "safari-web-extension://\(normalizedHost)"

        default:
            return nil
        }
    }

    public static func bearerToken(from request: Request) -> String? {
        guard let auth = request.headers["authorization"] else { return nil }
        let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Returns a request once the headers and the full body have arrived.
    static func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return nil }
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body.prefix(length)))
    }
}
