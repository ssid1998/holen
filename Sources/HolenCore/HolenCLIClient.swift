import Foundation

public enum HolenCLICommand: Equatable, Sendable {
    case get(url: URL, tag: String?, sourceApp: String?, fileName: String?, referrer: String?)
    case annotate(path: String, sourceApp: String?, url: String?, tag: String?)
    case hold(path: String, seconds: Double)
    case help
}

public struct HolenCLIOptions: Equatable, Sendable {
    public var command: HolenCLICommand
    public var port: UInt16
    public var token: String?
    public var tokenFile: URL?

    public init(command: HolenCLICommand, port: UInt16 = LocalServer.port, token: String? = nil, tokenFile: URL? = nil) {
        self.command = command
        self.port = port
        self.token = token
        self.tokenFile = tokenFile
    }
}

public enum HolenCLIError: LocalizedError, Equatable {
    case invalidArguments(String)
    case missingToken(URL)
    case httpError(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg): msg
        case .missingToken(let url): "Missing Holen API token. Expected token file at \(url.path) (is Holen running?)"
        case .httpError(let status, let message): "Holen bridge error (HTTP \(status)): \(message)"
        }
    }
}

public enum HolenCLIParser {
    public static let usageText = """
    Usage:
      holen get <url> [--tag <tag>] [--source <app>] [--filename <name>] [--referrer <url>]
      holen annotate <path> [--source <app>] [--url <url>] [--tag <tag>]
      holen hold <path> [--seconds <n> | --minutes <n>]

    Options:
      --port <port>        Local Holen HTTP port (default: \(LocalServer.port) or HOLEN_PORT)
      --token <token>      Bearer token (default: HOLEN_API_TOKEN or Application Support/Holen/api-token)
      --token-file <path>  Path to bearer token file
      -h, --help           Show this help message
    """

    public static func parse(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> HolenCLIOptions {
        guard let subcommand = arguments.first else {
            return HolenCLIOptions(command: .help)
        }
        if subcommand == "-h" || subcommand == "--help" || subcommand == "help" {
            return HolenCLIOptions(command: .help)
        }

        var port = environment["HOLEN_PORT"].flatMap(UInt16.init) ?? LocalServer.port
        var token = environment["HOLEN_API_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        var tokenFile: URL?

        var positionals: [String] = []
        var tag: String?
        var sourceApp: String?
        var fileName: String?
        var referrer: String?
        var urlString: String?
        var seconds: Double?
        var minutes: Double?

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            func nextValue(flag: String) throws -> String {
                guard i + 1 < arguments.count else {
                    throw HolenCLIError.invalidArguments("Missing value for \(flag)")
                }
                i += 1
                return arguments[i]
            }

            switch arg {
            case "-h", "--help":
                return HolenCLIOptions(command: .help, port: port, token: token, tokenFile: tokenFile)
            case "--port":
                let raw = try nextValue(flag: arg)
                guard let parsed = UInt16(raw), parsed > 0 else {
                    throw HolenCLIError.invalidArguments("Invalid port: \(raw)")
                }
                port = parsed
            case "--token":
                token = try nextValue(flag: arg)
            case "--token-file":
                let raw = try nextValue(flag: arg)
                tokenFile = URL(fileURLWithPath: resolvePath(raw, currentDirectory: currentDirectory, homeDirectory: homeDirectory))
            case "--tag":
                tag = try nextValue(flag: arg)
            case "--source":
                sourceApp = try nextValue(flag: arg)
            case "--filename":
                fileName = try nextValue(flag: arg)
            case "--referrer":
                referrer = try nextValue(flag: arg)
            case "--url":
                urlString = try nextValue(flag: arg)
            case "--seconds":
                let raw = try nextValue(flag: arg)
                guard let val = Double(raw), val.isFinite, val > 0 else {
                    throw HolenCLIError.invalidArguments("Invalid --seconds value: \(raw)")
                }
                seconds = val
            case "--minutes":
                let raw = try nextValue(flag: arg)
                guard let val = Double(raw), val.isFinite, val > 0 else {
                    throw HolenCLIError.invalidArguments("Invalid --minutes value: \(raw)")
                }
                minutes = val
            default:
                if arg.hasPrefix("-") {
                    throw HolenCLIError.invalidArguments("Unknown option: \(arg)")
                }
                positionals.append(arg)
            }
            i += 1
        }

        switch subcommand {
        case "get":
            guard let rawURL = positionals.first,
                  let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme),
                  url.host != nil else {
                throw HolenCLIError.invalidArguments("`holen get` requires a valid http/https URL")
            }
            return HolenCLIOptions(
                command: .get(url: url, tag: tag, sourceApp: sourceApp ?? "Terminal", fileName: fileName, referrer: referrer),
                port: port,
                token: token,
                tokenFile: tokenFile
            )

        case "annotate":
            guard let rawPath = positionals.first else {
                throw HolenCLIError.invalidArguments("`holen annotate` requires a file path")
            }
            let resolvedPath = resolvePath(rawPath, currentDirectory: currentDirectory, homeDirectory: homeDirectory)
            return HolenCLIOptions(
                command: .annotate(path: resolvedPath, sourceApp: sourceApp, url: urlString, tag: tag),
                port: port,
                token: token,
                tokenFile: tokenFile
            )

        case "hold":
            guard let rawPath = positionals.first else {
                throw HolenCLIError.invalidArguments("`holen hold` requires a file path")
            }
            if seconds != nil && minutes != nil {
                throw HolenCLIError.invalidArguments("Specify either --seconds or --minutes, not both")
            }
            let resolvedDuration = seconds ?? minutes.map { $0 * 60.0 } ?? 600.0
            let resolvedPath = resolvePath(rawPath, currentDirectory: currentDirectory, homeDirectory: homeDirectory)
            return HolenCLIOptions(
                command: .hold(path: resolvedPath, seconds: resolvedDuration),
                port: port,
                token: token,
                tokenFile: tokenFile
            )

        default:
            throw HolenCLIError.invalidArguments("Unknown subcommand: \(subcommand)")
        }
    }

    public static func resolvePath(_ raw: String, currentDirectory: URL, homeDirectory: URL) -> String {
        if raw == "~" {
            return homeDirectory.path
        }
        if raw.hasPrefix("~/") {
            return homeDirectory.path + String(raw.dropFirst(1))
        }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL.path
        }
        return currentDirectory.appendingPathComponent(raw).standardizedFileURL.path
    }
}

public enum HolenCLIRunner {
    #if HOLEN_BETA
    public static let supportFolder = "Holen Beta"
    #else
    public static let supportFolder = "Holen"
    #endif
    public static var defaultTokenURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(supportFolder).appendingPathComponent("api-token")
    }

    @discardableResult
    public static func execute(
        options: HolenCLIOptions,
        session: URLSession = .shared,
        defaultTokenFile: URL = HolenCLIRunner.defaultTokenURL
    ) async throws -> Data {
        if case .help = options.command {
            return Data(HolenCLIParser.usageText.utf8)
        }

        let tokenURL = options.tokenFile ?? defaultTokenFile
        guard let bearer = options.token ?? BridgeAuthStore.readToken(from: tokenURL) else {
            throw HolenCLIError.missingToken(tokenURL)
        }

        let endpointPath: String
        let payload: [String: Any]

        switch options.command {
        case .help:
            return Data(HolenCLIParser.usageText.utf8)
        case .get(let url, let tag, let sourceApp, let fileName, let referrer):
            endpointPath = "/v1/download"
            var dict: [String: Any] = ["url": url.absoluteString]
            if let tag { dict["tag"] = tag }
            if let sourceApp { dict["sourceApp"] = sourceApp }
            if let fileName { dict["fileName"] = fileName }
            if let referrer { dict["referrer"] = referrer }
            payload = dict
        case .annotate(let path, let sourceApp, let url, let tag):
            endpointPath = "/v1/files/annotate"
            var dict: [String: Any] = ["path": path]
            if let sourceApp { dict["sourceApp"] = sourceApp }
            if let url { dict["url"] = url }
            if let tag { dict["tag"] = tag }
            payload = dict
        case .hold(let path, let seconds):
            endpointPath = "/v1/files/hold"
            payload = ["path": path, "seconds": seconds]
        }

        let endpointURL = URL(string: "http://127.0.0.1:\(options.port)\(endpointPath)")!
        var request = URLRequest(url: endpointURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("127.0.0.1:\(options.port)", forHTTPHeaderField: "Host")
        request.setValue("cli", forHTTPHeaderField: "X-Holen-Client")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HolenCLIError.httpError(status: 0, message: "Invalid server response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let parsedError = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw HolenCLIError.httpError(
                status: http.statusCode,
                message: parsedError ?? String(decoding: data, as: UTF8.self)
            )
        }
        return data
    }
}
