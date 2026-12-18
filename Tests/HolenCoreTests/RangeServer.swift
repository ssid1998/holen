import Foundation
import Network
@testable import HolenCore

/// A loopback file server for engine tests. It honors `Range` unless told not to,
/// sends in throttled chunks so a test can pause mid-download, and counts concurrent requests.
final class RangeServer: @unchecked Sendable {
    let payload: Data
    let supportsRanges: Bool
    let chunkDelay: TimeInterval
    let contentDisposition: String?
    private let queue = DispatchQueue(label: "range-server")
    private var listener: NWListener!
    private var open = 0
    private(set) var peakConnections = 0
    private(set) var rangeRequests: [String] = []
    private(set) var acceptEncodings: [String] = []
    /// Sent as ETag; a request whose If-Range differs gets the whole file with 200, per RFC 9110.
    var etag: String? {
        get { queue.sync { _etag } }
        set { queue.sync { _etag = newValue } }
    }
    private var _etag: String?

    init(size: Int, supportsRanges: Bool = true, chunkDelay: TimeInterval = 0, contentDisposition: String? = nil) throws {
        payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        self.supportsRanges = supportsRanges
        self.chunkDelay = chunkDelay
        self.contentDisposition = contentDisposition
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        ready.wait()
    }

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file.bin")! }
    var stats: (peak: Int, ranges: [String]) { queue.sync { (peakConnections, rangeRequests) } }
    var acceptEncodingsSnapshot: [String] { queue.sync { acceptEncodings } }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, _ in
            let buffer = buffer + (data ?? Data())
            if let request = LocalServer.parse(buffer) {
                respond(request, connection)
            } else if !done {
                read(connection, buffer)
            }
        }
    }

    private func respond(_ request: LocalServer.Request, _ connection: NWConnection) {
        open += 1
        peakConnections = max(peakConnections, open)
        var lower = 0, upper = payload.count - 1, status = "200 OK", extra = "Accept-Ranges: none\r\n"
        acceptEncodings.append(request.headers["accept-encoding"] ?? "")
        let ifRangeMatches = request.headers["if-range"].map { $0 == _etag } ?? true
        if supportsRanges, ifRangeMatches, let range = request.headers["range"] {
            rangeRequests.append(range)
            let bounds = range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-", omittingEmptySubsequences: false)
            lower = Int(bounds[0]) ?? 0
            if bounds.count > 1, let end = Int(bounds[1]) { upper = min(end, payload.count - 1) }
            status = "206 Partial Content"
            extra = "Content-Range: bytes \(lower)-\(upper)/\(payload.count)\r\n"
        }
        if let contentDisposition { extra += "Content-Disposition: \(contentDisposition)\r\n" }
        if let _etag { extra += "ETag: \(_etag)\r\n" }
        let head = "HTTP/1.1 \(status)\r\n\(extra)Content-Length: \(upper - lower + 1)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [self] _ in
            sendBody(connection, from: lower, to: upper + 1)
        })
    }

    private func sendBody(_ connection: NWConnection, from: Int, to: Int) {
        guard from < to else {
            open -= 1
            return connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                   completion: .contentProcessed { _ in connection.cancel() })
        }
        let next = min(to, from + 32 * 1024)
        connection.send(content: payload.subdata(in: from..<next), completion: .contentProcessed { [self] error in
            if error != nil { open -= 1; return }
            queue.asyncAfter(deadline: .now() + chunkDelay) { self.sendBody(connection, from: next, to: to) }
        })
    }
}
