import Foundation
import Network

/// The loopback HTTP API the browser extension calls (see docs/local-api.md).
/// Requests must carry `X-MDM-Client: extension`. Browsers only send custom headers cross-origin after a
/// CORS preflight, and the server rejects every preflight, so ordinary web pages cannot reach it.
public final class LocalServer: @unchecked Sendable {
    public static let port: UInt16 = 47321

    public struct Request: Sendable {
        public var method: String
        public var path: String
        public var headers: [String: String]
        public var body: Data
    }

    public struct Response: Sendable {
        public var status: Int
        public var body: Data

        public static func json(_ value: some Encodable, status: Int = 200) -> Response {
            Response(status: status, body: (try? JSONEncoder().encode(value)) ?? Data())
        }

        public static func error(_ message: String, status: Int) -> Response {
            .json(["error": message], status: status)
        }
    }

    public typealias Handler = @Sendable (Request) async -> Response

    private let handler: Handler
    private let queue = DispatchQueue(label: "mdm.server")
    private var listener: NWListener?

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        // The port can still be held for a moment by a MDM that just quit, so keep trying.
        listener.stateUpdateHandler = { [weak self] state in
            guard case .failed = state, let self else { return }
            listener.cancel()
            self.queue.asyncAfter(deadline: .now() + 1) { try? self.start() }
        }
        listener.start(queue: queue)
        self.listener = listener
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

    private func route(_ request: Request) async -> Response {
        guard Self.isTrusted(request) else { return .error("Forbidden", status: 403) }
        return await handler(request)
    }

    private func send(_ response: Response, on connection: NWConnection) {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found"][response.status] ?? "Error"
        let head = "HTTP/1.1 \(response.status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// The custom header blocks cross-origin pages (it forces a preflight, which is refused).
    /// The Host check blocks DNS rebinding, where a page's own hostname is pointed at 127.0.0.1.
    static func isTrusted(_ request: Request) -> Bool {
        guard request.method != "OPTIONS", request.headers["x-mdm-client"] == "extension",
              ["127.0.0.1:\(port)", "localhost:\(port)"].contains(request.headers["host"]?.lowercased()) else { return false }
        guard let origin = request.headers["origin"] else { return true }
        return origin.hasPrefix("chrome-extension://")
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
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body.prefix(length)))
    }
}
