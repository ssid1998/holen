import Foundation

public enum RemoteFile {
    /// The file's size from a one-byte range request, read from the headers only.
    public static func size(of url: URL, headers: [String: String]) async -> Int64? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let session = SecureDNSProxy.shared.session()
        defer { session.finishTasksAndInvalidate() }
        guard let (bytes, response) = try? await session.bytes(for: request), let http = response as? HTTPURLResponse else { return nil }
        bytes.task.cancel()
        if http.statusCode == 206 { return PartTransfer.totalFromContentRange(http.value(forHTTPHeaderField: "Content-Range")) }
        return http.statusCode == 200 && http.expectedContentLength >= 0 ? http.expectedContentLength : nil
    }
}
