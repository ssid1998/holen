import CryptoKit
import Darwin
import Foundation

public enum MediaSetupStatus: Equatable, Sendable {
    case notSetUp
    case preparing
    case ready(version: String)
    case blockedBySystemSecurity
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var userMessage: String? {
        switch self {
        case .notSetUp:
            return nil
        case .preparing:
            return "Preparing…"
        case .ready(let version):
            return version.isEmpty ? "Ready." : "Ready (yt-dlp \(version))."
        case .blockedBySystemSecurity:
            return "macOS couldn’t verify the media helper. Video and audio downloads aren’t available yet."
        case .failed(let reason):
            return reason
        }
    }
}

public enum MediaSecurityPrompt {
    public static let privacySecuritySettingsURLs: [URL] = [
        URL(string: "x-apple.systempreferences:com.apple.preference.security?General")!,
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!,
        URL(string: "x-apple.systempreferences:com.apple.preference.security")!,
    ]

    public static func instructions(binaryPresent: Bool) -> String {
        if binaryPresent {
            return "Open System Settings → Privacy & Security, scroll to Security, and click Open Anyway next to “yt-dlp_macos”, “Python”, or its bundled helpers, then click Check Again. Installing yt-dlp via Homebrew (brew install yt-dlp) avoids these prompts."
        }
        return "“yt-dlp_macos” was moved to the Bin or removed. Click Try Again to re-download it, click Done if macOS asks about “yt-dlp_macos” or “Python”, then allow it in System Settings → Privacy & Security. Installing yt-dlp via Homebrew (brew install yt-dlp) avoids these prompts."
    }

    public static func retryButtonTitle(binaryPresent: Bool) -> String {
        binaryPresent ? "Check Again" : "Try Again"
    }
}

public enum MediaError: LocalizedError {
    case ytDlpUnavailable(String)
    case extractionFailed(String)
    case unknownOption

    public var errorDescription: String? {
        switch self {
        case .ytDlpUnavailable(let reason): "Could not set up yt-dlp: \(reason)"
        case .extractionFailed(let reason) where reason.contains("confirm you’re not a bot") || reason.contains("confirm you're not a bot"):
            "YouTube wants to confirm you're not a bot. Sign in to YouTube in your browser, then try again."
        case .extractionFailed(let reason) where reason.hasPrefix("Unsupported URL") || reason.contains("Unsupported URL:"):
            "Holen can't find a downloadable video on this page"
        case .extractionFailed(let reason) where reason.contains("CERTIFICATE_VERIFY_FAILED"):
            "This site's security certificate isn't trusted by macOS, so Holen won't download from it"
        case .extractionFailed(let reason):
            // yt-dlp appends a bug-report plea to many errors; it means nothing to Holen's user.
            reason.components(separatedBy: "; please report this issue")[0]
        case .unknownOption: "That quality is no longer available"
        }
    }
}

/// Runs yt-dlp to read a video page. Holen keeps its own self-updating copy of yt-dlp,
/// because YouTube breaks old versions within weeks. It uses the folder build: the single-file build
/// unpacks itself on every run, and macOS re-scans those fresh files, which cost about 9 s per probe.
public actor MediaResolver {
    public static let enabledKey = "mediaDownloadsEnabled"
    public static let verifiedVersionKey = "mediaDownloadsVerifiedVersion"
    public static var isEnabled: Bool { isEnabled(defaults: .standard) }
    public static func isEnabled(defaults: UserDefaults) -> Bool { defaults.bool(forKey: enabledKey) }

    public typealias BinaryInstaller = @Sendable (URL) async throws -> Void
    public typealias ProcessRunner = @Sendable (URL, [String], [String: String]?) async throws -> ProcessResult

    private static let assetName = "yt-dlp_macos.zip"
    private static let releaseURL = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos.zip")!
    private static let checksumsURL = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS")!
    private static let updateInterval: TimeInterval = 3 * 24 * 3600
    private static let cacheLifetime: TimeInterval = 15 * 60
    private static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]

    private let installDirectory: URL
    private let installer: BinaryInstaller
    private let processRunner: ProcessRunner
    private let systemBinaryProvider: @Sendable () -> URL?
    private var binary: URL { installDirectory.appendingPathComponent("yt-dlp_macos") }
    private var verifiedSystemBinary: URL?
    private var cache: [URL: (date: Date, catalog: MediaCatalog)] = [:]
    private var install: Task<Void, Error>?
    private let cookieDirectory: URL
    private let trustFile: URL
    private var trustWritten = false
    private var cookieJars: [URL: URL] = [:]
    /// Hashes of cookie jars that made extraction fail while the same page
    /// probed fine signed-out (YouTube serves yt-dlp an unparseable page
    /// for some signed-in cookie sets: "The page needs to be reloaded.").
    /// A rejected jar is skipped until the browser sends different cookies.
    private var rejectedCookieJars: [URL: Int] = [:]
    private var referers: [URL: String] = [:]

    public init(
        supportDirectory: URL,
        installer: BinaryInstaller? = nil,
        processRunner: ProcessRunner? = nil,
        systemBinaryProvider: (@Sendable () -> URL?)? = nil
    ) {
        installDirectory = supportDirectory.appendingPathComponent("bin/yt-dlp")
        self.installer = installer ?? { directory in
            try await Self.download(into: directory)
        }
        self.processRunner = processRunner ?? { executable, arguments, environment in
            try await Self.run(executable, arguments, environment: environment)
        }
        self.systemBinaryProvider = systemBinaryProvider ?? { Self.findTool("yt-dlp") }
        cookieDirectory = supportDirectory.appendingPathComponent("Cookies")
        trustFile = supportDirectory.appendingPathComponent("trusted-certificates.pem")
        try? FileManager.default.removeItem(at: cookieDirectory)
    }

    /// The browser's cookies for a page, so yt-dlp sees what a signed-in user sees
    /// (YouTube's bot check, age-restricted and members-only videos).
    public func remember(cookies: [BrowserCookie], for page: URL) throws {
        if cookies.isEmpty, cookieJars[page] == nil { return }
        let contents = BrowserCookie.netscapeFile(cookies)
        if let jar = cookieJars[page], (try? String(contentsOf: jar, encoding: .utf8)) == contents { return }
        // Signed in, signed out, or switched accounts: the cached formats may no longer apply.
        cache[page] = nil
        guard !cookies.isEmpty else {
            if let jar = cookieJars.removeValue(forKey: page) { try? FileManager.default.removeItem(at: jar) }
            return
        }
        try FileManager.default.createDirectory(at: cookieDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = cookieJars[page] ?? cookieDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data(contents.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        cookieJars[page] = file
    }

    private func cookieJarHash(_ jar: URL) -> Int? { (try? Data(contentsOf: jar))?.hashValue }

    private func isRejectedCookieJar(_ jar: URL, for page: URL) -> Bool {
        guard let rejected = rejectedCookieJars[page], let hash = cookieJarHash(jar) else { return false }
        return rejected == hash
    }

    private func rejectCookieJar(_ jar: URL, for page: URL) {
        if let hash = cookieJarHash(jar) { rejectedCookieJars[page] = hash }
    }

    /// A stream playlist found by the browser usually needs the page that played it as its Referer.
    public func remember(referer: String?, for page: URL) {
        guard let referer, !referer.isEmpty, referers[page] != referer else { return }
        referers[page] = referer
        cache[page] = nil
    }

    public static var ffmpeg: URL? { findTool("ffmpeg") }

    static func findTool(_ name: String) -> URL? {
        searchPaths.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func catalog(for page: URL) async throws -> MediaCatalog {
        if let hit = cache[page], Date().timeIntervalSince(hit.date) < Self.cacheLifetime { return hit.catalog }
        let executable = try await resolveExecutable()
        // YouTube always has plain HTTPS formats, so its HLS manifest is a wasted request.
        let arguments = ["-J", "--no-playlist", "--no-warnings", "--extractor-args", "youtube:skip=hls"] + sharedArguments(for: page)
        var result = try await processRunner(executable, arguments + [page.absoluteString], trustEnvironment())
        if result.status != 0, let jar = cookieJars[page], !isRejectedCookieJar(jar, for: page),
           let cookieIndex = arguments.firstIndex(of: "--cookies") {
            // Some signed-in cookie sets make YouTube serve a page yt-dlp
            // cannot parse ("[youtube] …: The page needs to be reloaded.")
            // while the same video probes fine signed-out. Retry once
            // without cookies; if that works, stop sending this jar for
            // the page (a changed jar from the browser is tried again).
            var retryArguments = arguments
            retryArguments.removeSubrange(cookieIndex...(cookieIndex + 1))
            if let retry = try? await processRunner(executable, retryArguments + [page.absoluteString], trustEnvironment()),
               retry.status == 0 {
                rejectCookieJar(jar, for: page)
                result = retry
            }
        }
        guard result.status == 0 else {
            let line = result.stderr.split(separator: "\n").last { $0.hasPrefix("ERROR") } ?? "yt-dlp failed"
            throw MediaError.extractionFailed(String(line).replacingOccurrences(of: "ERROR: ", with: ""))
        }
        guard let info = try? JSONDecoder().decode(MediaInfo.self, from: result.stdout) else {
            throw MediaError.extractionFailed("No downloadable video found on this page")
        }
        let catalog = MediaCatalog(info: info, canTranscodeContainers: Self.ffmpeg != nil)
        cache[page] = (Date(), catalog)
        return catalog
    }

    private func sharedArguments(for page: URL) -> [String] {
        var arguments: [String] = []
        // YouTube needs a JavaScript runtime for most formats; yt-dlp only looks for deno by default.
        if let (runtime, path) = ["deno", "node", "bun"].lazy.compactMap({ name in Self.findTool(name).map { (name, $0) } }).first {
            arguments += ["--js-runtimes", "\(runtime):\(path.path)"]
        }
        if let jar = cookieJars[page], !isRejectedCookieJar(jar, for: page) { arguments += ["--cookies", jar.path] }
        if let ffmpeg = Self.ffmpeg { arguments += ["--ffmpeg-location", ffmpeg.path] }
        if let referer = referers[page] { arguments += ["--referer", referer] }
        // Use the system list written by trustEnvironment() instead of yt-dlp's bundled one.
        arguments += ["--compat-options", "no-certifi"]
        if let proxy = SecureDNSProxy.shared.proxyArgument { arguments += ["--proxy", proxy] }
        return arguments
    }

    /// A yt-dlp download of a streamed format into `outputBase` plus the format's extension.
    /// `--continue` lets a paused stream pick up its finished fragments.
    public func streamJob(page: URL, format: String, outputBase: URL, speedLimit: Int64?,
                          onProgress: @escaping @Sendable (StreamJob.Progress) -> Void) async throws -> StreamJob {
        let executable = try await resolveExecutable()
        let arguments = [
            "--no-playlist", "--newline", "--progress", "--no-simulate", "--continue", "--no-warnings",
            "--progress-template", StreamJob.progressTemplate, "--print", "after_move:PATH %(filepath)s",
            "-f", format, "--merge-output-format", "mp4", "-o", outputBase.path + ".%(ext)s",
        ] + (speedLimit.map { ["--limit-rate", String($0)] } ?? []) + sharedArguments(for: page) + [page.absoluteString]
        return StreamJob(executable: executable, arguments: arguments, environment: trustEnvironment(), onProgress: onProgress)
    }

    /// Resolves fresh stream URLs. Stream URLs expire after a few hours, so resuming refreshes them.
    public func resolve(page: URL, optionID: String, fresh: Bool = false) async throws -> MediaCatalog.Resolved {
        if fresh { cache[page] = nil }
        guard let resolved = try await catalog(for: page).resolve(optionID: optionID) else { throw MediaError.unknownOption }
        return resolved
    }

    private var isDownloadedBinaryInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: binary.path)
    }

    public var hasInstalledFallbackBinary: Bool {
        isDownloadedBinaryInstalled
    }

    public var isBinaryInstalled: Bool {
        if let systemBinary = systemBinaryProvider(),
           FileManager.default.isExecutableFile(atPath: systemBinary.path) {
            return true
        }
        return isDownloadedBinaryInstalled
    }

    private func resolveExecutable() async throws -> URL {
        if let systemBinary = systemBinaryProvider(),
           FileManager.default.isExecutableFile(atPath: systemBinary.path) {
            if verifiedSystemBinary == systemBinary {
                return systemBinary
            }
            if await verifyExecutable(systemBinary).isReady {
                verifiedSystemBinary = systemBinary
                return systemBinary
            }
        }
        verifiedSystemBinary = nil
        try await ensureInstalled()
        return binary
    }

    /// Prefers a verified system/Homebrew yt-dlp; otherwise installs yt-dlp_macos and verifies it.
    @discardableResult
    public func prepare() async -> MediaSetupStatus {
        if let systemBinary = systemBinaryProvider(),
           FileManager.default.isExecutableFile(atPath: systemBinary.path) {
            let status = await verifyExecutable(systemBinary)
            if status.isReady {
                verifiedSystemBinary = systemBinary
                return status
            }
        }
        verifiedSystemBinary = nil
        do {
            try await ensureInstalled()
        } catch let error as MediaError {
            install = nil
            return .failed(error.localizedDescription)
        } catch {
            install = nil
            return .failed(MediaError.ytDlpUnavailable(error.localizedDescription).localizedDescription)
        }
        return await verifyExecutable(binary)
    }

    /// Verifies the system or already-installed yt-dlp binary without triggering a download.
    public func verifyInstalledBinary() async -> MediaSetupStatus {
        if let systemBinary = systemBinaryProvider(),
           FileManager.default.isExecutableFile(atPath: systemBinary.path) {
            let status = await verifyExecutable(systemBinary)
            if status.isReady {
                verifiedSystemBinary = systemBinary
                return status
            }
        }
        verifiedSystemBinary = nil
        guard isDownloadedBinaryInstalled else { return .notSetUp }
        return await verifyExecutable(binary)
    }

    private func verifyExecutable(_ executable: URL) async -> MediaSetupStatus {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return .notSetUp }
        do {
            let result = try await processRunner(executable, ["--version"], nil)
            let version = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let exists = FileManager.default.isExecutableFile(atPath: executable.path)
            let status = Self.classifyVerificationResult(
                result,
                version: version,
                binaryExists: exists,
                hasQuarantine: Self.hasQuarantineAttribute(at: executable)
            )
            if !status.isReady, executable == binary {
                install = nil
            }
            return status
        } catch {
            if executable == binary {
                install = nil
            }
            if Self.isSecurityLaunchError(
                error,
                binaryExists: FileManager.default.isExecutableFile(atPath: executable.path),
                hasQuarantine: Self.hasQuarantineAttribute(at: executable)
            ) {
                return .blockedBySystemSecurity
            }
            return .failed("Could not start the media helper: \(error.localizedDescription)")
        }
    }

    static func classifyVerificationResult(
        _ result: ProcessResult,
        version: String,
        binaryExists: Bool,
        hasQuarantine: Bool
    ) -> MediaSetupStatus {
        if result.status == 0 && result.terminationReason == .exit {
            return .ready(version: version)
        }
        if result.terminationReason == .uncaughtSignal || !binaryExists {
            return .blockedBySystemSecurity
        }
        let lowerStderr = result.stderr.lowercased()
        let securityKeywords = [
            "code signature", "quarantine", "malware", "not opened",
            "cannot be opened", "killed", "gatekeeper", "developer cannot be verified",
        ]
        if securityKeywords.contains(where: lowerStderr.contains) || (hasQuarantine && result.status != 0) {
            return .blockedBySystemSecurity
        }
        let detail = result.stderr
            .split(whereSeparator: \.isNewline)
            .last
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let detail, !detail.isEmpty {
            return .failed("Could not start the media helper: \(detail)")
        }
        return .failed("Could not start the media helper (exit \(result.status)).")
    }

    static func isSecurityLaunchError(
        _ error: Error,
        binaryExists: Bool,
        hasQuarantine: Bool
    ) -> Bool {
        if !binaryExists || hasQuarantine {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && [1, 13, 80, 81].contains(nsError.code) {
            return true
        }
        let desc = nsError.localizedDescription.lowercased()
        return desc.contains("permission") || desc.contains("not permitted") || desc.contains("quarantine")
    }

    static func hasQuarantineAttribute(at url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    private func ensureInstalled() async throws {
        if let install { return try await install.value }
        let directory = installDirectory, binary = binary, installer = installer
        let task = Task {
            let fm = FileManager.default
            if fm.isExecutableFile(atPath: binary.path) {
                let installed = (try? fm.attributesOfItem(atPath: directory.path)[.modificationDate] as? Date) ?? .distantPast
                if Date().timeIntervalSince(installed) > Self.updateInterval {
                    Task.detached { try? await installer(directory) }
                }
                return
            }
            do {
                try await installer(directory)
            } catch let error as MediaError {
                throw error
            } catch {
                throw MediaError.ytDlpUnavailable(error.localizedDescription)
            }
        }
        install = task
        do {
            try await task.value
        } catch {
            install = nil
            throw error
        }
    }

    /// Extracts the expected lowercase SHA-256 hex digest for `assetName` from a `SHA2-256SUMS` file.
    static func parseSHA256(for assetName: String, from sumsText: String) -> String? {
        for rawLine in sumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            let filePart = String(parts[1]).trimmingCharacters(in: .whitespaces)
            let normalizedFile = filePart.hasPrefix("*") ? String(filePart.dropFirst()) : filePart
            if normalizedFile == assetName || normalizedFile.hasSuffix("/" + assetName) {
                guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { return nil }
                return hash
            }
        }
        return nil
    }

    /// Computes streaming SHA-256 for a file and verifies it against `expectedHex`.
    static func verifySHA256(fileURL: URL, expectedHex: String) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualHex == expectedHex.lowercased() else {
            throw MediaError.ytDlpUnavailable("yt-dlp checksum verification failed")
        }
    }

    /// Unpacks the latest release next to the current one after SHA-256 verification, then swaps it in.
    private static func download(into directory: URL) async throws {
        let fm = FileManager.default
        let (sumsData, sumsResponse) = try await URLSession.shared.data(from: checksumsURL)
        guard (sumsResponse as? HTTPURLResponse)?.statusCode == 200,
              let sumsText = String(data: sumsData, encoding: .utf8),
              let expectedHash = parseSHA256(for: assetName, from: sumsText) else {
            throw MediaError.ytDlpUnavailable("could not fetch yt-dlp SHA-256 checksums")
        }
        let (zip, response) = try await URLSession.shared.download(from: releaseURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MediaError.ytDlpUnavailable("download failed") }
        try verifySHA256(fileURL: zip, expectedHex: expectedHash)
        let staging = directory.deletingLastPathComponent().appendingPathComponent("yt-dlp-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let unzip = try await run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, staging.path])
        guard unzip.status == 0, fm.isExecutableFile(atPath: staging.appendingPathComponent("yt-dlp_macos").path) else {
            throw MediaError.ytDlpUnavailable("could not unpack yt-dlp")
        }
        try? fm.removeItem(at: directory)
        try fm.moveItem(at: staging, to: directory)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
    }

    public struct ProcessResult: Sendable {
        public var status: Int32
        public var terminationReason: Process.TerminationReason
        public var stdout: Data
        public var stderr: String

        public init(
            status: Int32,
            terminationReason: Process.TerminationReason = .exit,
            stdout: Data = Data(),
            stderr: String = ""
        ) {
            self.status = status
            self.terminationReason = terminationReason
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    /// Points yt-dlp at the certificates macOS trusts, written once per launch.
    private func trustEnvironment() -> [String: String] {
        if !trustWritten {
            try? Data(SystemTrust.pemBundle().utf8).write(to: trustFile, options: .atomic)
            trustWritten = true
        }
        return ProcessInfo.processInfo.environment.merging(["SSL_CERT_FILE": trustFile.path]) { _, new in new }
    }

    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            if let environment { process.environment = environment }
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            do {
                try process.run()
            } catch {
                return continuation.resume(throwing: error)
            }
            DispatchQueue.global().async {
                var stderr = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    stderr = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let stdout = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: ProcessResult(
                    status: process.terminationStatus,
                    terminationReason: process.terminationReason,
                    stdout: stdout,
                    stderr: String(decoding: stderr, as: UTF8.self)
                ))
            }
        }
    }
}
