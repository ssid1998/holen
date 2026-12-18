import Foundation

/// Lets yt-dlp download a streamed video (HLS or DASH) that Holen's segmented engine can't fetch,
/// and reports its progress line by line.
public final class StreamJob: @unchecked Sendable {
    public struct Progress: Sendable, Equatable {
        public var received: Int64
        public var total: Int64?
        public var speed: Double
    }

    static let progressTemplate = "download:Holen %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s %(progress.speed)s"

    private let process = Process()
    private let onProgress: @Sendable (Progress) -> Void
    private let lock = NSLock()
    private var cancelled = false

    var executableURL: URL? { process.executableURL }

    init(executable: URL, arguments: [String], environment: [String: String], onProgress: @escaping @Sendable (Progress) -> Void) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        self.onProgress = onProgress
    }

    /// Runs to the end and returns the finished file.
    public func run() async throws -> URL {
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let lines = LineCollector()
        out.fileHandleForReading.readabilityHandler = { [onProgress] handle in
            for line in lines.append(handle.availableData) {
                if let progress = Self.parseProgress(line) { onProgress(progress) }
            }
        }
        let stderr = LineCollector()
        err.fileHandleForReading.readabilityHandler = { handle in _ = stderr.append(handle.availableData) }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { [self] process in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                let remaining = lines.append(out.fileHandleForReading.readDataToEndOfFile()) + lines.flush()
                let path = (lines.all + remaining).last { $0.hasPrefix("PATH ") }.map { String($0.dropFirst(5)) }
                if lock.withLock({ cancelled }) {
                    continuation.resume(throwing: CancellationError())
                } else if process.terminationStatus == 0, let path {
                    continuation.resume(returning: URL(fileURLWithPath: path))
                } else {
                    let error = (stderr.all + stderr.flush()).last { $0.hasPrefix("ERROR") } ?? "yt-dlp stopped"
                    continuation.resume(throwing: MediaError.extractionFailed(error.replacingOccurrences(of: "ERROR: ", with: "")))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public func cancel() {
        lock.withLock { cancelled = true }
        if process.isRunning { process.terminate() }
    }

    static func parseProgress(_ line: String) -> Progress? {
        let fields = line.split(separator: " ")
        guard fields.count == 5, fields[0] == "Holen", let received = Double(fields[1]) else { return nil }
        return Progress(received: Int64(received), total: (Double(fields[2]) ?? Double(fields[3])).map { Int64($0) },
                        speed: Double(fields[4]) ?? 0)
    }
}

/// Splits a byte stream into lines across reads.
private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private(set) var all: [String] = []

    func append(_ data: Data) -> [String] {
        lock.withLock {
            buffer.append(data)
            var lines: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            all += lines.filter { $0.hasPrefix("PATH ") || $0.hasPrefix("ERROR") }
            return lines
        }
    }

    func flush() -> [String] {
        lock.withLock {
            defer { buffer.removeAll() }
            return buffer.isEmpty ? [] : [String(decoding: buffer, as: UTF8.self)]
        }
    }
}
