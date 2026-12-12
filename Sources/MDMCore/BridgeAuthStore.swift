import Darwin
import Foundation
import Security

/// Manages local HTTP bridge credentials in Application Support/Stow:
/// - `api-token` (`0600`) bearer token for `StowCLI` / local agents
/// - single-use pairing code for Chromium MV3 extension pairing (`POST /v1/pair`)
/// - `extension-tokens.json` (`0600`) for paired extension bearer tokens
public final class BridgeAuthStore: @unchecked Sendable {
    public let supportDirectory: URL
    public let apiTokenURL: URL
    public let extensionTokensURL: URL

    private let lock = NSLock()
    private var apiToken: String
    private var extensionTokens: Set<String>
    private var activePairingCode: String
    private var lastExtensionPing: TimeInterval?

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
        self.apiTokenURL = supportDirectory.appendingPathComponent("api-token")
        self.extensionTokensURL = supportDirectory.appendingPathComponent("extension-tokens.json")
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        self.apiToken = Self.loadOrCreateAPIToken(at: apiTokenURL)
        self.extensionTokens = Self.loadExtensionTokens(at: extensionTokensURL)
        self.activePairingCode = Self.randomPairingCode()
    }

    public func currentAPIToken() -> String {
        lock.lock()
        defer { lock.unlock() }
        return apiToken
    }

    public func currentPairingCode() -> String {
        lock.lock()
        defer { lock.unlock() }
        return activePairingCode
    }

    @discardableResult
    public func rotatePairingCode() -> String {
        lock.lock()
        defer { lock.unlock() }
        activePairingCode = Self.randomPairingCode()
        return activePairingCode
    }

    /// Consumes the current one-time pairing code and issues a new extension bearer token.
    /// Returns `nil` if the pairing code does not match (or was already used).
    public func exchangePairingCode(_ candidate: String) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        guard Self.constantTimeEqual(trimmed, activePairingCode) else {
            return nil
        }

        // Single-use: invalidate immediately and rotate so replays fail.
        activePairingCode = Self.randomPairingCode()
        let issuedToken = Self.randomHexToken(byteCount: 32)
        extensionTokens.insert(issuedToken)
        Self.saveExtensionTokens(extensionTokens, to: extensionTokensURL)
        return issuedToken
    }

    public func isValidBearerToken(_ token: String, clientType: String?) -> Bool {
        guard !token.isEmpty else { return false }
        lock.lock()
        let currentCLI = apiToken
        let currentExt = extensionTokens
        lock.unlock()

        switch clientType {
        case "extension":
            return currentExt.contains(where: { Self.constantTimeEqual(token, $0) })
        case "cli":
            return Self.constantTimeEqual(token, currentCLI)
        default:
            return false
        }
    }

    func recordExtensionPing() {
        lock.lock()
        defer { lock.unlock() }
        lastExtensionPing = ProcessInfo.processInfo.systemUptime
    }

    /// A valid pairing token alone says nothing about whether a browser is running.
    public var hasRecentExtensionPing: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let lastExtensionPing else { return false }
        return ProcessInfo.processInfo.systemUptime - lastExtensionPing < 30
    }

    public static func readToken(from url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Helpers

    private static func loadOrCreateAPIToken(at url: URL) -> String {
        if let existing = readToken(from: url) {
            _ = chmod(url.path, 0o600)
            return existing
        }
        let generated = randomHexToken(byteCount: 32)
        writeSecretFile(Data((generated + "\n").utf8), to: url)
        return generated
    }

    private static func loadExtensionTokens(at url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(list)
    }

    private static func saveExtensionTokens(_ tokens: Set<String>, to url: URL) {
        guard let data = try? JSONEncoder().encode(Array(tokens).sorted()) else { return }
        writeSecretFile(data, to: url)
    }

    private static func writeSecretFile(_ data: Data, to url: URL) {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private static func randomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func randomPairingCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}
