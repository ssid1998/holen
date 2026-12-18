import Foundation

public enum BrowserEngine: String, Codable, Equatable, Sendable {
    case chromium
    case webkitUnpacked
    case safari
}

public struct SupportedBrowser: Identifiable, Equatable, Sendable {
    public let id: String            // Bundle identifier
    public let displayName: String
    public let shortName: String
    public let engine: BrowserEngine
    public let extensionsPage: String?
    public let supportsDirectSetup: Bool
    public let aliases: [String]

    public init(
        id: String,
        displayName: String,
        shortName: String,
        engine: BrowserEngine,
        extensionsPage: String?,
        supportsDirectSetup: Bool,
        aliases: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.engine = engine
        self.extensionsPage = extensionsPage
        self.supportsDirectSetup = supportsDirectSetup
        self.aliases = aliases
    }
}

public struct InstalledBrowser: Identifiable, Equatable, Sendable {
    public let browser: SupportedBrowser
    public let appURL: URL

    public var id: String { browser.id }
    public var displayName: String { browser.displayName }

    public init(browser: SupportedBrowser, appURL: URL) {
        self.browser = browser
        self.appURL = appURL
    }
}

public enum BrowserConnectionState: Equatable, Sendable {
    case checking
    case connected(activeCount: Int, totalCount: Int)
    case pairedInactive(totalCount: Int)
    case notConnected
    case setupUnavailable

    public var statusText: String {
        switch self {
        case .checking:
            return "Checking…"
        case .connected(_, let totalCount):
            return totalCount > 1 ? "Connected (\(totalCount) profiles)" : "Connected"
        case .pairedInactive(let totalCount):
            return totalCount > 1 ? "Paired · Not active (\(totalCount) profiles)" : "Paired · Not active"
        case .notConnected:
            return "Not connected"
        case .setupUnavailable:
            return "Setup not available yet"
        }
    }

    public var isPaired: Bool {
        switch self {
        case .connected, .pairedInactive:
            return true
        case .checking, .notConnected, .setupUnavailable:
            return false
        }
    }

    /// Display ordering tier for browser lists: connected browsers first,
    /// then paired-but-inactive, checking (transient), not connected, and
    /// setup unavailable last.
    public var displayPriority: Int {
        switch self {
        case .connected: return 0
        case .pairedInactive: return 1
        case .checking: return 2
        case .notConnected: return 3
        case .setupUnavailable: return 4
        }
    }
}

public struct BrowserRowModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let installedBrowser: InstalledBrowser?
    public let title: String
    public let state: BrowserConnectionState
    public let connections: [ExtensionConnection]
    public let isOtherConnectionRow: Bool

    public init(
        id: String,
        installedBrowser: InstalledBrowser?,
        title: String,
        state: BrowserConnectionState,
        connections: [ExtensionConnection],
        isOtherConnectionRow: Bool = false
    ) {
        self.id = id
        self.installedBrowser = installedBrowser
        self.title = title
        self.state = state
        self.connections = connections
        self.isOtherConnectionRow = isOtherConnectionRow
    }
}

public enum BrowserCatalog {
    /// Active ping/heartbeat window (90 s accommodates 30-60 s extension alarms without flickering).
    public static let activeConnectionWindow: TimeInterval = 90

    public static let supportedBrowsers: [SupportedBrowser] = [
        SupportedBrowser(
            id: "com.google.Chrome",
            displayName: "Google Chrome",
            shortName: "Chrome",
            engine: .chromium,
            extensionsPage: "chrome://extensions",
            supportsDirectSetup: true,
            aliases: ["chrome", "google chrome"]
        ),
        SupportedBrowser(
            id: "com.brave.Browser",
            displayName: "Brave Browser",
            shortName: "Brave",
            engine: .chromium,
            extensionsPage: "brave://extensions",
            supportsDirectSetup: true,
            aliases: ["brave", "brave browser"]
        ),
        SupportedBrowser(
            id: "company.thebrowser.Browser",
            displayName: "Arc",
            shortName: "Arc",
            engine: .chromium,
            extensionsPage: "arc://extensions",
            supportsDirectSetup: true,
            aliases: ["arc"]
        ),
        SupportedBrowser(
            id: "company.thebrowser.dia",
            displayName: "Dia",
            shortName: "Dia",
            engine: .chromium,
            extensionsPage: "dia://extensions",
            supportsDirectSetup: true,
            aliases: ["dia"]
        ),
        SupportedBrowser(
            id: "com.officecommun.search",
            displayName: "Search",
            shortName: "Search",
            engine: .webkitUnpacked,
            extensionsPage: nil,
            supportsDirectSetup: true,
            aliases: ["search"]
        ),
        SupportedBrowser(
            id: "com.apple.Safari",
            displayName: "Safari",
            shortName: "Safari",
            engine: .safari,
            extensionsPage: nil,
            supportsDirectSetup: true,
            aliases: ["safari"]
        ),
    ]

    public static func defaultSearchDirectories(fileManager: FileManager = .default) -> [URL] {
        var dirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
        ]
        if let userApps = fileManager.urls(for: .applicationDirectory, in: .userDomainMask).first {
            dirs.append(userApps)
        }
        return dirs
    }

    public static func canonicalBrowserID(for reportedName: String?) -> String? {
        guard let raw = reportedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        return supportedBrowsers.first { browser in
            browser.id.lowercased() == raw || browser.aliases.contains(raw)
        }?.id
    }

    public static func discoverInstalledBrowsers(
        searchDirectories: [URL] = defaultSearchDirectories(),
        appLocator: ((String) -> URL?)? = nil,
        fileManager: FileManager = .default
    ) -> [InstalledBrowser] {
        var foundByID: [String: URL] = [:]

        if let appLocator {
            for browser in supportedBrowsers {
                if let url = appLocator(browser.id), fileManager.fileExists(atPath: url.path) {
                    foundByID[browser.id] = url
                }
            }
        }

        let supportedByLowerID = Dictionary(
            uniqueKeysWithValues: supportedBrowsers.map { ($0.id.lowercased(), $0.id) }
        )

        for directory in searchDirectories {
            guard let items = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for item in items where item.pathExtension.lowercased() == "app" {
                let plistURL = item.appendingPathComponent("Contents/Info.plist")
                guard let data = try? Data(contentsOf: plistURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let rawBundleID = plist["CFBundleIdentifier"] as? String,
                      let canonicalID = supportedByLowerID[rawBundleID.lowercased()],
                      foundByID[canonicalID] == nil else {
                    continue
                }
                foundByID[canonicalID] = item
            }
        }

        return supportedBrowsers.compactMap { browser in
            guard let url = foundByID[browser.id] else { return nil }
            return InstalledBrowser(browser: browser, appURL: url)
        }
    }

    public static func resolveRows(
        installedBrowsers: [InstalledBrowser],
        connections: [ExtensionConnection],
        isChecking: Bool = false,
        now: Date = Date(),
        activeWindow: TimeInterval = activeConnectionWindow
    ) -> [BrowserRowModel] {
        var groupedByBrowserID: [String: [ExtensionConnection]] = [:]
        var unmatchedByLabel: [String: [ExtensionConnection]] = [:]
        let installedIDs = Set(installedBrowsers.map(\.id))

        for connection in connections {
            if let canonicalID = canonicalBrowserID(for: connection.browserName),
               installedIDs.contains(canonicalID) {
                groupedByBrowserID[canonicalID, default: []].append(connection)
            } else {
                let label: String
                if let canonicalID = canonicalBrowserID(for: connection.browserName),
                   let known = supportedBrowsers.first(where: { $0.id == canonicalID }) {
                    label = "\(known.displayName) (not installed)"
                } else {
                    label = "Other browser connection"
                }
                unmatchedByLabel[label, default: []].append(connection)
            }
        }

        var rows: [BrowserRowModel] = installedBrowsers.map { installed in
            let matches = (groupedByBrowserID[installed.id] ?? []).sorted { $0.pairedAt < $1.pairedAt }
            let state: BrowserConnectionState
            if isChecking {
                state = .checking
            } else if !matches.isEmpty {
                let activeCount = matches.filter { now.timeIntervalSince($0.lastSeenAt) <= activeWindow }.count
                state = activeCount > 0
                    ? .connected(activeCount: activeCount, totalCount: matches.count)
                    : .pairedInactive(totalCount: matches.count)
            } else if installed.browser.supportsDirectSetup {
                state = .notConnected
            } else {
                state = .setupUnavailable
            }
            return BrowserRowModel(
                id: installed.id,
                installedBrowser: installed,
                title: installed.displayName,
                state: state,
                connections: matches
            )
        }

        for label in unmatchedByLabel.keys.sorted() {
            let matches = (unmatchedByLabel[label] ?? []).sorted { $0.pairedAt < $1.pairedAt }
            let activeCount = matches.filter { now.timeIntervalSince($0.lastSeenAt) <= activeWindow }.count
            let state: BrowserConnectionState = isChecking
                ? .checking
                : (activeCount > 0
                    ? .connected(activeCount: activeCount, totalCount: matches.count)
                    : .pairedInactive(totalCount: matches.count))
            rows.append(
                BrowserRowModel(
                    id: "other:\(label)",
                    installedBrowser: nil,
                    title: label,
                    state: state,
                    connections: matches,
                    isOtherConnectionRow: true
                )
            )
        }

        return rows
    }

    /// Connected browsers sort to the top of the browser list (paired but
    /// inactive next, then not-connected and unavailable). The ordering is
    /// stable: rows within the same tier keep their catalog order, so the
    /// 1-second refresh never shuffles unrelated rows, and a browser that
    /// just connected moves to the top on its own.
    public static func sortedForDisplay(_ rows: [BrowserRowModel]) -> [BrowserRowModel] {
        rows.enumerated()
            .sorted { lhs, rhs in
                let lp = lhs.element.state.displayPriority
                let rp = rhs.element.state.displayPriority
                return lp != rp ? lp < rp : lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}

public struct PairingCodeCooldown: Equatable, Sendable {
    public static let defaultDurationSeconds = 30

    public let durationSeconds: Int
    public private(set) var remainingSeconds: Int

    public init(durationSeconds: Int = defaultDurationSeconds) {
        let clamped = max(0, durationSeconds)
        self.durationSeconds = clamped
        self.remainingSeconds = clamped
    }

    public var isEnabled: Bool {
        remainingSeconds == 0
    }

    public var buttonLabel: String {
        remainingSeconds > 0 ? "Generate again in \(remainingSeconds)s" : "Generate again"
    }

    public mutating func tick() {
        if remainingSeconds > 0 {
            remainingSeconds -= 1
        }
    }

    public mutating func reset() {
        remainingSeconds = durationSeconds
    }
}
