import CryptoKit
import Darwin
import Foundation
import Security

public struct ExtensionConnection: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let token: String
    public var origin: String?
    public var browserName: String?
    public var instanceID: String?
    public let pairedAt: Date
    public var lastSeenAt: Date

    public init(
        id: String,
        token: String,
        origin: String?,
        browserName: String?,
        instanceID: String?,
        pairedAt: Date,
        lastSeenAt: Date
    ) {
        self.id = id
        self.token = token
        self.origin = origin
        self.browserName = browserName
        self.instanceID = instanceID
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Manages local HTTP bridge credentials in Application Support/Holen:
/// - `api-token` (`0600`) bearer token for `HolenCLI` / local agents
/// - single-use pairing code for browser extension pairing (`POST /v1/pair`)
/// - `extension-tokens.json` (`0600`) for paired extension bearer tokens
/// - `extension-origins.json` (`0600`) for paired extension origins
/// - `extension-connections.json` (`0600`) for per-browser/profile connection records
public final class BridgeAuthStore: @unchecked Sendable {
    public static let maxFailedPairingAttempts = 5

    public let supportDirectory: URL
    public let apiTokenURL: URL
    public let extensionTokensURL: URL
    public let extensionOriginsURL: URL
    public let extensionConnectionsURL: URL

    private let lock = NSLock()
    private var apiToken: String
    private var extensionTokens: Set<String>
    private var extensionOrigins: Set<String>
    private var extensionConnections: [ExtensionConnection]
    private var activePairingCode: String
    private var failedPairingAttempts = 0
    private var lastExtensionPing: TimeInterval?

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
        self.apiTokenURL = supportDirectory.appendingPathComponent("api-token")
        self.extensionTokensURL = supportDirectory.appendingPathComponent("extension-tokens.json")
        self.extensionOriginsURL = supportDirectory.appendingPathComponent("extension-origins.json")
        self.extensionConnectionsURL = supportDirectory.appendingPathComponent("extension-connections.json")
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        self.apiToken = Self.loadOrCreateAPIToken(at: apiTokenURL)
        var loadedTokens = Self.loadStringSet(at: extensionTokensURL)
        var loadedOrigins = Set(
            Self.loadStringSet(at: extensionOriginsURL).compactMap(LocalServer.normalizedExtensionOrigin)
        )
        let loadedConnections = Self.loadConnections(at: extensionConnectionsURL)
        for conn in loadedConnections {
            loadedTokens.insert(conn.token)
            if let origin = conn.origin, let normalized = LocalServer.normalizedExtensionOrigin(origin) {
                loadedOrigins.insert(normalized)
            }
        }
        self.extensionTokens = loadedTokens
        self.extensionOrigins = loadedOrigins
        self.extensionConnections = loadedConnections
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
        failedPairingAttempts = 0
        return activePairingCode
    }

    /// Consumes the current one-time pairing code and issues a new extension bearer token.
    /// Records the caller's normalized `Origin`, browser identity, and profile instance ID,
    /// and rotates the pairing code after `maxFailedPairingAttempts` consecutive failures.
    /// Returns `nil` if the pairing code does not match (or was already used).
    public func exchangePairingCode(
        _ candidate: String,
        origin: String? = nil,
        browserName: String? = nil,
        instanceID: String? = nil,
        now: Date = Date()
    ) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedOrigin = origin.flatMap(LocalServer.normalizedExtensionOrigin)
        let cleanBrowser = Self.sanitizeMetadata(browserName, maxLength: 64)
        let cleanInstance = Self.sanitizeMetadata(instanceID, maxLength: 128)

        lock.lock()
        defer { lock.unlock() }

        guard !trimmed.isEmpty, Self.constantTimeEqual(trimmed, activePairingCode) else {
            failedPairingAttempts += 1
            if failedPairingAttempts >= Self.maxFailedPairingAttempts {
                activePairingCode = Self.randomPairingCode()
                failedPairingAttempts = 0
            }
            return nil
        }

        // Single-use: invalidate immediately and rotate so replays fail.
        activePairingCode = Self.randomPairingCode()
        failedPairingAttempts = 0
        let issuedToken = Self.randomHexToken(byteCount: 32)

        if let cleanInstance {
            let replacedTokens = Set(extensionConnections.filter { $0.instanceID == cleanInstance }.map(\.token))
            if !replacedTokens.isEmpty {
                extensionConnections.removeAll { $0.instanceID == cleanInstance }
                extensionTokens.subtract(replacedTokens)
            }
        }

        extensionTokens.insert(issuedToken)
        if let normalizedOrigin {
            extensionOrigins.insert(normalizedOrigin)
        }
        let record = ExtensionConnection(
            id: UUID().uuidString,
            token: issuedToken,
            origin: normalizedOrigin,
            browserName: cleanBrowser,
            instanceID: cleanInstance,
            pairedAt: now,
            lastSeenAt: now
        )
        extensionConnections.append(record)
        Self.reconcileOriginsLocked(
            extensionOrigins: &extensionOrigins,
            connections: extensionConnections
        )
        Self.saveStringSet(extensionTokens, to: extensionTokensURL)
        Self.saveStringSet(extensionOrigins, to: extensionOriginsURL)
        Self.saveConnections(extensionConnections, to: extensionConnectionsURL)
        return issuedToken
    }

    public func allConnections() -> [ExtensionConnection] {
        lock.lock()
        defer { lock.unlock() }
        let knownTokens = Set(extensionConnections.map(\.token))
        var all = extensionConnections
        for token in extensionTokens.sorted() where !knownTokens.contains(token) {
            all.append(
                ExtensionConnection(
                    id: Self.legacyConnectionID(for: token),
                    token: token,
                    origin: nil,
                    browserName: nil,
                    instanceID: nil,
                    pairedAt: .distantPast,
                    lastSeenAt: .distantPast
                )
            )
        }
        return all.sorted { ($0.pairedAt, $0.id) < ($1.pairedAt, $1.id) }
    }

    @discardableResult
    public func disconnectConnection(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        var removedTokens: [String] = []
        var removedOrigins: [String] = []

        if let index = extensionConnections.firstIndex(where: { $0.id == id }) {
            let removed = extensionConnections.remove(at: index)
            removedTokens.append(removed.token)
            if let origin = removed.origin {
                removedOrigins.append(origin)
            }
        } else if let legacyToken = extensionTokens.first(where: { Self.legacyConnectionID(for: $0) == id }) {
            removedTokens.append(legacyToken)
        } else {
            return false
        }

        for token in removedTokens {
            extensionTokens.remove(token)
        }
        for origin in removedOrigins {
            let stillUsed = extensionConnections.contains { $0.origin == origin }
            if !stillUsed {
                extensionOrigins.remove(origin)
            }
        }

        Self.saveStringSet(extensionTokens, to: extensionTokensURL)
        Self.saveStringSet(extensionOrigins, to: extensionOriginsURL)
        Self.saveConnections(extensionConnections, to: extensionConnectionsURL)
        return true
    }

    public func trustedExtensionOrigins() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return extensionOrigins
    }

    public func isTrustedExtensionOrigin(_ origin: String) -> Bool {
        guard let normalized = LocalServer.normalizedExtensionOrigin(origin) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return extensionOrigins.contains(normalized)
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

    public func recordExtensionActivity(
        token: String?,
        origin: String? = nil,
        browserName: String? = nil,
        instanceID: String? = nil,
        now: Date = Date()
    ) {
        let normalizedOrigin = origin.flatMap(LocalServer.normalizedExtensionOrigin)
        let cleanBrowser = Self.sanitizeMetadata(browserName, maxLength: 64)
        let cleanInstance = Self.sanitizeMetadata(instanceID, maxLength: 128)

        lock.lock()
        defer { lock.unlock() }

        lastExtensionPing = ProcessInfo.processInfo.systemUptime

        guard let token, !token.isEmpty,
              let matchedToken = extensionTokens.first(where: { Self.constantTimeEqual(token, $0) }) else {
            return
        }

        var metadataChanged = false
        var originAdded = false

        if let index = extensionConnections.firstIndex(where: { $0.token == matchedToken }) {
            let previousSeen = extensionConnections[index].lastSeenAt
            if let normalizedOrigin, extensionConnections[index].origin != normalizedOrigin {
                extensionConnections[index].origin = normalizedOrigin
                metadataChanged = true
            }
            if let cleanBrowser, extensionConnections[index].browserName != cleanBrowser {
                extensionConnections[index].browserName = cleanBrowser
                metadataChanged = true
            }
            if let cleanInstance, extensionConnections[index].instanceID != cleanInstance {
                extensionConnections[index].instanceID = cleanInstance
                metadataChanged = true
            }
            extensionConnections[index].lastSeenAt = now
            if let normalizedOrigin, !extensionOrigins.contains(normalizedOrigin) {
                extensionOrigins.insert(normalizedOrigin)
                originAdded = true
            }
            if metadataChanged || abs(now.timeIntervalSince(previousSeen)) >= 5 {
                Self.saveConnections(extensionConnections, to: extensionConnectionsURL)
            }
        } else {
            // Backfill legacy token from extension-tokens.json.
            let backfilled = ExtensionConnection(
                id: Self.legacyConnectionID(for: matchedToken),
                token: matchedToken,
                origin: normalizedOrigin,
                browserName: cleanBrowser,
                instanceID: cleanInstance,
                pairedAt: now,
                lastSeenAt: now
            )
            extensionConnections.append(backfilled)
            if let normalizedOrigin, !extensionOrigins.contains(normalizedOrigin) {
                extensionOrigins.insert(normalizedOrigin)
                originAdded = true
            }
            Self.saveConnections(extensionConnections, to: extensionConnectionsURL)
        }

        if originAdded {
            Self.saveStringSet(extensionOrigins, to: extensionOriginsURL)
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

    private static func loadConnections(at url: URL) -> [ExtensionConnection] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ExtensionConnection].self, from: data)) ?? []
    }

    private static func saveConnections(_ connections: [ExtensionConnection], to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(connections) else { return }
        writeSecretFile(data, to: url)
    }

    private static func sanitizeMetadata(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maxLength))
    }

    private static func legacyConnectionID(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "legacy-\(hex)"
    }

    private static func reconcileOriginsLocked(
        extensionOrigins: inout Set<String>,
        connections: [ExtensionConnection]
    ) {
        // Keep origins referenced by any connection (and preserve legacy origins if no connections track origins yet).
        for conn in connections {
            if let origin = conn.origin {
                extensionOrigins.insert(origin)
            }
        }
    }

    private static func loadStringSet(at url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(list)
    }

    private static func saveStringSet(_ values: Set<String>, to url: URL) {
        guard let data = try? JSONEncoder().encode(Array(values).sorted()) else { return }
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
