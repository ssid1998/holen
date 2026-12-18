import Foundation

public enum TransferError: Error, Equatable, Sendable {
    case http(Int)
    case network(String)
    case rangesIgnored
    case changedOnServer
    case disk(String)

    public var message: String {
        switch self {
        case .http(let code): "Server returned HTTP \(code)"
        case .network(let reason): reason
        case .rangesIgnored: "Server stopped honoring byte ranges"
        case .changedOnServer: "The file changed on the server. Remove it and download again."
        case .disk(let reason): "Could not write file: \(reason)"
        }
    }
}

/// Fetches one `Part` into `fileURL` over up to `maxConnections` parallel range requests.
/// Every callback and all mutable state live on `queue`, so the segment table needs no locks.
public final class PartTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public enum Outcome: Sendable {
        case completed(Part)
        case failed(TransferError, Part)
    }

    private static let maxRetries = 6
    /// Each request asks for at most this many bytes. Some servers (YouTube among them) throttle long
    /// responses to a trickle, so a worker re-requests in chunks instead of one long range.
    public static let requestChunk: Int64 = 4 * 1024 * 1024

    private let queue = DispatchQueue(label: "holen.transfer")
    private var part: Part
    private let fileURL: URL
    private let maxConnections: Int
    private let onFinish: @Sendable (Outcome) -> Void
    private let proxy: SecureDNSProxy
    private var session: URLSession?
    private var fd: Int32 = -1
    /// Task id → the segment it fills and the last byte it asked for.
    private var tasks: [Int: (segment: Int, requestEnd: Int64)] = [:]
    private var retries: [Int: Int] = [:]
    private var finished = false
    private var speedLimit: Int64?
    private var meterStart = DispatchTime.now()
    private var meterBytes: Int64 = 0
    /// Segments whose connection is waiting out the speed limit before its next request.
    private var paced: Set<Int> = []

    /// Called once with the first response, before any data is written.
    public var onFirstResponse: (@Sendable (HTTPURLResponse) -> Void)?

    public init(part: Part, fileURL: URL, maxConnections: Int, proxy: SecureDNSProxy = .shared, onFinish: @escaping @Sendable (Outcome) -> Void) {
        self.part = part
        self.fileURL = fileURL
        self.maxConnections = max(1, maxConnections)
        self.onFinish = onFinish
        self.proxy = proxy
    }

    public func start() {
        queue.async { [self] in
            if !part.acceptsRanges || part.segments.isEmpty {
                part.segments = [Segment(start: 0, end: .max)]
                part.acceptsRanges = false
                try? FileManager.default.removeItem(at: fileURL)
            }
            fd = open(fileURL.path, O_RDWR | O_CREAT, 0o644)
            guard fd >= 0 else { return finish(.disk(String(cString: strerror(errno)))) }
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue
            delegateQueue.maxConcurrentOperationCount = 1
            let config = URLSessionConfiguration.default
            config.httpMaximumConnectionsPerHost = maxConnections
            config.timeoutIntervalForRequest = 30
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            proxy.apply(to: config)
            session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
            fill()
            completeIfDone()
        }
    }

    /// Stops all connections and returns the part with progress so far.
    public func stop() -> Part {
        queue.sync {
            teardown()
            return part
        }
    }

    public struct Snapshot: Sendable {
        public var part: Part
        public var connections: Int
    }

    public func snapshot() -> Snapshot {
        queue.sync { Snapshot(part: part, connections: tasks.count) }
    }

    private func fill() {
        while !finished, tasks.count + paced.count < (part.acceptsRanges ? maxConnections : 1) {
            let busy = Set(tasks.values.map(\.segment)).union(paced)
            guard let assignment = SegmentPlanner.nextAssignment(segments: part.segments, busy: busy) else { return }
            launch(SegmentPlanner.apply(assignment, to: &part.segments))
        }
    }

    private func launch(_ index: Int) {
        guard let session, !finished else { return }
        let segment = part.segments[index]
        var request = URLRequest(url: part.url)
        for (name, value) in part.headers { request.setValue(value, forHTTPHeaderField: name) }
        // Never open-ended: YouTube throttles a long response, and over HTTP/3 that slows every stream sharing the connection.
        let requestEnd = min(segment.end, segment.next + chunkSize - 1)
        request.setValue("bytes=\(segment.next)-\(requestEnd)", forHTTPHeaderField: "Range")
        // Offsets must count bytes on the wire, so ask servers not to compress.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        tasks[task.taskIdentifier] = (index, requestEnd)
        task.resume()
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let index = tasks[dataTask.taskIdentifier]?.segment, let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        if let onFirstResponse, (200..<300).contains(http.statusCode) {
            self.onFirstResponse = nil
            onFirstResponse(http)
        }
        if http.statusCode == 206, let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
            completionHandler(.cancel)
            return finish(.rangesIgnored)
        }
        switch http.statusCode {
        case 206 where !part.acceptsRanges:
            // First response: learn the size, then let other connections split the range.
            // With an unknown size ("bytes 0-99/*") one connection keeps fetching chunks until the server runs out.
            part.acceptsRanges = true
            if let total = Self.totalFromContentRange(http.value(forHTTPHeaderField: "Content-Range")) {
                part.totalBytes = total
                part.segments[index].end = total - 1
            }
            completionHandler(.allow)
            fill()
        case 206:
            // Not If-Range: CDNs serve one file from many servers, each with its own ETag and date.
            // A different total size is what shows the file itself changed (the check IDM makes).
            if let known = part.totalBytes, let total = Self.totalFromContentRange(http.value(forHTTPHeaderField: "Content-Range")), total != known {
                completionHandler(.cancel)
                return finish(.changedOnServer)
            }
            completionHandler(.allow)
        case 200 where part.segments[index].next == 0 && !part.acceptsRanges:
            let length = http.expectedContentLength
            part.totalBytes = length >= 0 ? length : nil
            part.segments[index].end = length >= 0 ? length - 1 : .max
            completionHandler(.allow)
        case 200:
            completionHandler(.cancel)
            finish(.rangesIgnored)
        case 416 where part.segments[index].end == .max:
            let size = part.segments[index].next
            part.totalBytes = size
            part.segments[index].end = size - 1
            completionHandler(.cancel)
        default:
            completionHandler(.cancel)
            if http.statusCode == 429 || http.statusCode >= 500 {
                tasks.removeValue(forKey: dataTask.taskIdentifier)
                retry(index, reason: .http(http.statusCode))
            } else {
                finish(.http(http.statusCode))
            }
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let (index, requestEnd) = tasks[dataTask.taskIdentifier], !finished else { return }
        let segment = part.segments[index]
        let count = Int(min(Int64(data.count), segment.remaining))
        if count > 0 {
            guard write(data.prefix(count), at: segment.next) else { return }
            part.segments[index].received += Int64(count)
            retries[index] = 0
            meter(count)
        }
        if part.segments[index].isDone {
            tasks.removeValue(forKey: dataTask.taskIdentifier)
            dataTask.cancel()
            fill()
            completeIfDone()
        } else if part.acceptsRanges, part.segments[index].next > requestEnd {
            tasks.removeValue(forKey: dataTask.taskIdentifier)
            dataTask.cancel()
            relaunch(index)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let index = tasks.removeValue(forKey: task.taskIdentifier)?.segment, !finished else { return }
        if error == nil, part.segments[index].end == .max {
            let size = part.segments[index].next
            part.segments[index].end = size - 1
            part.totalBytes = size
        }
        if part.segments[index].isDone {
            fill()
            completeIfDone()
        } else {
            retry(index, reason: .network(error?.localizedDescription ?? "Connection closed early"))
        }
    }

    /// Bytes per second across all connections, or nil for no limit.
    public func setSpeedLimit(_ bytesPerSecond: Int64?) {
        queue.async { [self] in
            speedLimit = bytesPerSecond
            meterStart = .now()
            meterBytes = 0
        }
    }

    /// With a limit, requests shrink to about a quarter second of the allowance across all connections,
    /// so pacing between requests keeps the rate close to the limit.
    private var chunkSize: Int64 {
        guard let speedLimit else { return Self.requestChunk }
        return min(Self.requestChunk, max(64 * 1024, speedLimit / 4 / Int64(maxConnections)))
    }

    private func meter(_ count: Int) {
        guard speedLimit != nil else { return }
        if Double(DispatchTime.now().uptimeNanoseconds - meterStart.uptimeNanoseconds) / 1e9 > 3 {
            meterStart = .now()
            meterBytes = 0
        }
        meterBytes += Int64(count)
    }

    /// Starts the segment's next request, after a wait if the bytes so far are ahead of the limit.
    private func relaunch(_ index: Int) {
        guard let speedLimit, speedLimit > 0 else { return launch(index) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - meterStart.uptimeNanoseconds) / 1e9
        let due = Double(meterBytes) / Double(speedLimit) - elapsed
        guard due > 0.005 else { return launch(index) }
        paced.insert(index)
        queue.asyncAfter(deadline: .now() + due) { [self] in
            paced.remove(index)
            guard !finished, !part.segments[index].isDone else { return }
            launch(index)
        }
    }

    private func retry(_ index: Int, reason: TransferError) {
        let attempt = (retries[index] ?? 0) + 1
        retries[index] = attempt
        guard attempt <= Self.maxRetries, part.acceptsRanges || part.segments[index].received == 0 else {
            return finish(reason)
        }
        queue.asyncAfter(deadline: .now() + Double(attempt)) { [self] in
            guard !finished, !tasks.values.contains(where: { $0.segment == index }), !part.segments[index].isDone else { return }
            launch(index)
        }
    }

    private func write(_ data: Data, at offset: Int64) -> Bool {
        var written = 0
        let ok = data.withUnsafeBytes { buffer -> Bool in
            while written < buffer.count {
                let n = pwrite(fd, buffer.baseAddress! + written, buffer.count - written, off_t(offset) + off_t(written))
                if n < 0 { return false }
                written += n
            }
            return true
        }
        if !ok { finish(.disk(String(cString: strerror(errno)))) }
        return ok
    }

    private func completeIfDone() {
        guard !finished, tasks.isEmpty, part.isComplete else { return }
        teardown()
        let part = part
        onFinish(.completed(part))
    }

    private func finish(_ error: TransferError) {
        guard !finished else { return }
        teardown()
        let part = part
        onFinish(.failed(error, part))
    }

    private func teardown() {
        guard !finished else { return }
        finished = true
        session?.invalidateAndCancel()
        session = nil
        tasks.removeAll()
        if fd >= 0 { close(fd) }
        fd = -1
    }

    static func totalFromContentRange(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        return Int64(header[header.index(after: slash)...])
    }
}
