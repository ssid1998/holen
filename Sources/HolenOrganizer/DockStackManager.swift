import AppKit
import CoreFoundation
import Foundation

/// Abstracts reading and writing the Dock `persistent-others` array so production uses
/// `CFPreferences` (`com.apple.dock`) while unit tests use an isolated temporary plist file.
public protocol DockPreferencesBackend: Sendable {
    func readPersistentOthers() throws -> [[String: Any]]
    func writePersistentOthers(_ items: [[String: Any]]) throws
    func exportFullBackup(to url: URL) throws
}

public enum DockStackError: LocalizedError, Equatable {
    case invalidDockPreferences
    case bookmarkCreationFailed(String)
    case recentTileAlreadyExists

    public var errorDescription: String? {
        switch self {
        case .invalidDockPreferences:
            "Unable to read Dock preferences."
        case .bookmarkCreationFailed(let path):
            "Unable to create Dock bookmark for \(path)."
        case .recentTileAlreadyExists:
            "Holen is already in your Dock."
        }
    }
}

/// Production backend writing through macOS `CFPreferences` API (`AD-22`).
public struct CFPreferencesDockBackend: DockPreferencesBackend {
    public let domain: String

    public init(domain: String = "com.apple.dock") {
        self.domain = domain
    }

    public func readPersistentOthers() throws -> [[String: Any]] {
        CFPreferencesAppSynchronize(domain as CFString)
        guard let raw = CFPreferencesCopyAppValue("persistent-others" as CFString, domain as CFString) else {
            return []
        }
        guard let array = raw as? [[String: Any]] else {
            throw DockStackError.invalidDockPreferences
        }
        return array
    }

    public func writePersistentOthers(_ items: [[String: Any]]) throws {
        CFPreferencesSetAppValue("persistent-others" as CFString, items as CFArray, domain as CFString)
        guard CFPreferencesAppSynchronize(domain as CFString) else {
            throw DockStackError.invalidDockPreferences
        }
    }

    public func exportFullBackup(to url: URL) throws {
        CFPreferencesAppSynchronize(domain as CFString)
        let dict = CFPreferencesCopyMultiple(nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Isolated plist-file backend for safe unit testing without touching real `com.apple.dock.plist`.
public struct PlistFileDockBackend: DockPreferencesBackend {
    public let plistURL: URL

    public init(plistURL: URL) {
        self.plistURL = plistURL
    }

    public func readPersistentOthers() throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return [] }
        let data = try Data(contentsOf: plistURL)
        guard !data.isEmpty else { return [] }
        guard let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DockStackError.invalidDockPreferences
        }
        guard let raw = root["persistent-others"] else { return [] }
        guard let items = raw as? [[String: Any]] else {
            throw DockStackError.invalidDockPreferences
        }
        return items
    }

    public func writePersistentOthers(_ items: [[String: Any]]) throws {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            if !data.isEmpty {
                guard let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw DockStackError.invalidDockPreferences
                }
                root = parsed
            }
        }
        root["persistent-others"] = items
        let encoded = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: plistURL, options: .atomic)
    }

    public func exportFullBackup(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            try data.write(to: url, options: .atomic)
        } else {
            let encoded = try PropertyListSerialization.data(fromPropertyList: [:], format: .xml, options: 0)
            try encoded.write(to: url, options: .atomic)
        }
    }
}

public struct DockSwapMetadata: Codable, Equatable, Sendable {
    public var isActive: Bool
    public var addedNewTile: Bool
    public var recentFolderPath: String
    public var originalEntryPlistData: Data?
    public var fullBackupPath: String
    public var swappedEntryPlistData: Data?

    public init(
        isActive: Bool,
        addedNewTile: Bool,
        recentFolderPath: String,
        originalEntryPlistData: Data?,
        fullBackupPath: String,
        swappedEntryPlistData: Data? = nil
    ) {
        self.isActive = isActive
        self.addedNewTile = addedNewTile
        self.recentFolderPath = recentFolderPath
        self.originalEntryPlistData = originalEntryPlistData
        self.fullBackupPath = fullBackupPath
        self.swappedEntryPlistData = swappedEntryPlistData
    }
}

public enum DockDisableOutcome: Equatable, Sendable {
    case restoredOriginal
    case removedAddedTile
    case leftUntouchedUserModified
    case alreadyInactive
}

/// Manages swapping Apple's Dock `Downloads` stack to Holen's APFS-hardlinked `Recent Downloads` folder
/// and selectively restoring only that single entry on disable (AD-22 / §6A.3).
public actor DockStackManager {
    public static let enabledKey = "showRecentDownloadsInDock"
    /// Display name of Holen's Dock stack tile. The folder on disk keeps
    /// its internal name; only the Dock label (and folder icon) changed
    /// when the tile was renamed from "Recent Downloads" to "Holen".
    public static let tileLabel = "Holen"
    /// `displayas` value that renders the folder icon in front of the
    /// Dock tile (Folder display) instead of the newest file (Stack).
    public static let folderDisplayValue = 1

    public let backend: any DockPreferencesBackend
    public let supportDirectory: URL
    public let downloadsDirectory: URL
    public let recentDirectory: URL

    private let stateURL: URL
    private let fullBackupURL: URL
    private let restartDockHandler: @Sendable () -> Void
    private let folderIconApplier: @Sendable (URL) -> Void
    private let bookmarkBuilder: @Sendable (URL) -> Data?
    private let dockProcessIDSetProvider: @Sendable () -> Set<Int32>
    private let settleAfterRestartHandler: @Sendable (Set<Int32>) -> Void
    private let maxRestartAttempts: Int
    private let adoptionGraceBeforeRestart: TimeInterval

    public init(
        backend: any DockPreferencesBackend = CFPreferencesDockBackend(),
        supportDirectory: URL,
        downloadsDirectory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0],
        recentDirectory: URL,
        restartDock: (@Sendable () -> Void)? = nil,
        folderIconApplier: (@Sendable (URL) -> Void)? = nil,
        bookmarkBuilder: (@Sendable (URL) -> Data?)? = nil,
        dockProcessID: (@Sendable () -> Int32?)? = nil,
        settleAfterRestart: (@Sendable (Int32?) -> Void)? = nil,
        maxEnableRestartAttempts: Int = 6
    ) {
        let usesDefaultRestart = restartDock == nil
        // Track the SET of Dock PIDs: Macs with a Sidecar display run
        // two Dock processes, and watching only the first `pgrep`
        // line can miss restarts (proven live 18 Dec 2026).
        let resolvedProcessIDSetProvider: @Sendable () -> Set<Int32>
        if let dockProcessID {
            resolvedProcessIDSetProvider = { dockProcessID().map { [$0] } ?? [] }
        } else if usesDefaultRestart {
            resolvedProcessIDSetProvider = { Self.defaultDockProcessIDs() }
        } else {
            resolvedProcessIDSetProvider = { [] }
        }
        self.backend = backend
        self.supportDirectory = supportDirectory
        self.downloadsDirectory = downloadsDirectory
        self.recentDirectory = recentDirectory
        self.stateURL = supportDirectory.appendingPathComponent("dock-swap-state.json")
        self.fullBackupURL = supportDirectory.appendingPathComponent("com.apple.dock.backup.plist")
        self.restartDockHandler = restartDock ?? { Self.restartDockProcesses() }
        self.bookmarkBuilder = bookmarkBuilder ?? { url in
            try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        // Custom restart handlers (tests/harness) skip the real folder
        // icon write unless a fake applier is injected; the production
        // path stamps the Holen folder icon (amber folder wearing the
        // complete white needle) on the Recent folder so the Dock tile
        // wears it in front of the stack.
        if let folderIconApplier {
            self.folderIconApplier = folderIconApplier
        } else if usesDefaultRestart {
            self.folderIconApplier = { folder in Self.applyHolenFolderIcon(to: folder) }
        } else {
            self.folderIconApplier = { _ in }
        }
        self.dockProcessIDSetProvider = resolvedProcessIDSetProvider
        if let settleAfterRestart {
            self.settleAfterRestartHandler = { before in
                settleAfterRestart(before.sorted().first)
            }
        } else if usesDefaultRestart {
            self.settleAfterRestartHandler = { before in
                Self.waitForNewDockProcesses(before: before, provider: resolvedProcessIDSetProvider)
            }
        } else {
            // Custom restart handlers (tests/harness) settle instantly;
            // the post-restart readback in commitEnable still verifies.
            self.settleAfterRestartHandler = { _ in }
        }
        self.maxRestartAttempts = max(1, maxEnableRestartAttempts)
        // Real Dock only: a brief pause between the verified write and
        // the restart lets the running Dock adopt the new tiles into
        // memory, so its exit-time preference write carries them
        // instead of the stale set. Custom restart handlers skip it.
        self.adoptionGraceBeforeRestart = usesDefaultRestart ? 0.75 : 0
    }

    /// Restarts every Dock process with SIGKILL. Proven live
    /// 18 Dec 2026: a plain `killall Dock` (SIGTERM) loses twice
    /// over — the outgoing Dock writes its stale in-memory tiles
    /// back over our verified write as it exits (poisoning the
    /// cfprefsd cache the respawn then loads), and a long-lived
    /// Sidecar Dock ignores SIGTERM entirely and keeps running
    /// with the stale set. SIGKILL prevents the exit-time write
    /// and kills both; the Dock relaunches automatically and
    /// loads the tiles we just wrote and verified.
    private static func restartDockProcesses() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["-9", "Dock"]
        try? process.run()
        process.waitUntilExit()
    }

    /// Current Dock process IDs via `pgrep -x Dock` (all of them:
    /// a Sidecar display runs a second Dock process).
    private static func defaultDockProcessIDs() -> Set<Int32> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "Dock"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Set(text.split(separator: "\n").compactMap { Int32($0) })
    }

    /// Waits until the Dock PID set changes (a restart happened),
    /// bounded, then a short grace period for the Dock to finish
    /// loading and `cfprefsd` to settle before the caller reads
    /// preferences back.
    private static func waitForNewDockProcesses(before: Set<Int32>, provider: @Sendable () -> Set<Int32>) {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if provider() != before { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    public func currentState() -> DockSwapMetadata? {
        loadState()
    }

    /// Detects whether the user manually changed or removed Holen's swapped Dock tile.
    public func isSwappedTileIntact() throws -> Bool {
        guard let state = loadState(), state.isActive else { return false }
        let items = try backend.readPersistentOthers()
        return findTileIndex(in: items, matchingDirectoryPath: state.recentFolderPath) != nil
    }

    /// Re-stamps the folder icon so the file peeking behind the Holen
    /// folder is the newest Recent download. Called whenever the
    /// Recent store changes and once at launch; a no-op unless the
    /// Dock swap is active.
    public func refreshFolderIcon() {
        guard loadState()?.isActive == true else { return }
        folderIconApplier(recentDirectory)
    }

    /// One-time identity repair for swaps created by older builds: their
    /// tile kept the Downloads tile's GUID, and because the Dock caches
    /// tile icons by GUID the tile kept showing the cached blue
    /// Downloads folder icon (proven live 18 Dec 2026). Re-running
    /// `enable()` rewrites such a tile with a fresh GUID exactly once;
    /// after that the GUID no longer matches the original and this is
    /// a no-op. Errors are swallowed (best-effort launch repair).
    public func repairActiveSwapIfNeeded() {
        guard loadState()?.isActive == true else { return }
        _ = try? enable()
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let int = value as? Int64 { return int }
        if let int = value as? Int { return Int64(int) }
        return nil
    }

    /// Stamps the Holen folder icon onto the Recent folder so the Dock
    /// stack tile shows it in front. The Recent store never deletes
    /// untracked files, so the `Icon\r` file survives pruning.
    private static func applyHolenFolderIcon(to folder: URL) {
        let icon: NSImage
        if let folderIcon = makeHolenFolderIcon(latestFileIcon: latestRecentFileIcon(in: folder)) {
            icon = folderIcon
        } else {
            let appPath = Bundle.main.bundleURL.path.contains(".app")
                ? Bundle.main.bundlePath
                : "/Applications/Holen.app"
            guard FileManager.default.fileExists(atPath: appPath) else { return }
            icon = NSWorkspace.shared.icon(forFile: appPath)
        }
        _ = NSWorkspace.shared.setIcon(icon, forFile: folder.path, options: [])
    }

    /// Newest regular file in the Recent folder (by creation, then
    /// modification date), skipping the stamped folder icon file
    /// itself. This is the file whose icon peeks from behind the
    /// Holen folder in the Dock tile.
    static func latestRecentFile(in folder: URL) -> URL? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return nil
        }
        var best: (url: URL, created: Date, modified: Date)?
        for url in urls where url.lastPathComponent != "Icon\r" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let created = values.creationDate ?? .distantPast
            let modified = values.contentModificationDate ?? .distantPast
            if best == nil || (created, modified) > (best!.created, best!.modified) {
                best = (url, created, modified)
            }
        }
        return best?.url
    }

    static func latestRecentFileIcon(in folder: URL) -> NSImage? {
        guard let url = latestRecentFile(in: folder) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// The Dock stack's folder icon: a native amber folder wearing the
    /// complete white Needle Down Burst mark — exact Figma path (Logo
    /// Exploration node 1:2697, unclipped: tall center spike, both side
    /// spikes, wide wings, bottom point), scaled into the folder front.
    /// Drawn in code at 1024px so every install stamps it without
    /// bundling a raster asset. Design space is 512pt, top-left origin
    /// (y down); points flip into the bitmap's bottom-left origin.
    /// `latestFileIcon` (the newest Recent file's real icon, when
    /// known) peeks from behind the folder back, like the newest
    /// item in a Dock stack; generic cards are used when it is nil.
    static func makeHolenFolderIcon(latestFileIcon: NSImage? = nil) -> NSImage? {
        let side = 1024
        let scale = CGFloat(side) / 512
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * scale, y: CGFloat(side) - y * scale)
        }
        func npt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            // Needle local coords -> folder design coords (translate 150.6, 200; scale 1.32).
            pt(150.6 + 1.32 * x, 200 + 1.32 * y)
        }
        func cgColor(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
        func roundedRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
            CGPath(
                roundedRect: CGRect(x: x * scale, y: CGFloat(side) - (y + h) * scale, width: w * scale, height: h * scale),
                cornerWidth: r * scale, cornerHeight: r * scale, transform: nil
            )
        }
        guard let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setAllowsAntialiasing(true)
        func gradientFill(_ path: CGPath, _ colors: [CGColor], locations: [CGFloat], from: CGPoint, to: CGPoint) {
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) {
                ctx.drawLinearGradient(gradient, start: from, end: to, options: [])
            }
            ctx.restoreGState()
        }

        // File cards peeking behind the folder, drawn first so the
        // folder back/front cover their lower halves: the Dock stack
        // look (compare a Stack tile whose newest item fronts the
        // pile) while the Holen folder itself stays in front. macOS
        // has no live mode for files-behind-a-custom-folder-icon:
        // Stack fronts the newest file instead, Folder shows the
        // folder clean — so the peek is part of the stamped icon.
        func peekCard(centerX: CGFloat, centerY: CGFloat, width: CGFloat, height: CGFloat, degrees: CGFloat, fill: CGColor) {
            ctx.saveGState()
            let centre = pt(centerX, centerY)
            ctx.translateBy(x: centre.x, y: centre.y)
            ctx.rotate(by: degrees * .pi / 180)
            let rect = CGRect(x: -width * scale / 2, y: -height * scale / 2, width: width * scale, height: height * scale)
            let path = CGPath(roundedRect: rect, cornerWidth: 14 * scale, cornerHeight: 14 * scale, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(fill)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(cgColor(0x64748B, 0.35))
            ctx.setLineWidth(2 * scale)
            ctx.strokePath()
            ctx.restoreGState()
        }
        // The newest download's own icon, drawn bare (no card) behind
        // the folder like the items in a real Dock stack: the folder
        // back covers its lower half, its top stays recognizable.
        func peekIcon(_ icon: CGImage, centerX: CGFloat, centerY: CGFloat, size: CGFloat, degrees: CGFloat) {
            ctx.saveGState()
            let centre = pt(centerX, centerY)
            ctx.translateBy(x: centre.x, y: centre.y)
            ctx.rotate(by: degrees * .pi / 180)
            let side = size * scale
            ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 6 * scale, color: cgColor(0x0F172A, 0.22))
            ctx.draw(icon, in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side))
            ctx.restoreGState()
        }
        peekCard(centerX: 330, centerY: 178, width: 150, height: 185, degrees: -5, fill: cgColor(0xFFFFFF))
        var proposedRect = NSRect(x: 0, y: 0, width: 512, height: 512)
        if let latestCG = latestFileIcon?.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            peekIcon(latestCG, centerX: 400, centerY: 124, size: 134, degrees: 6)
        } else {
            peekCard(centerX: 385, centerY: 170, width: 132, height: 172, degrees: 4, fill: cgColor(0xEDF2F7))
        }

        // Folder back with tab (deeper amber gradient + soft drop shadow).
        let back = CGMutablePath()
        back.move(to: pt(44, 120))
        back.addCurve(to: pt(87, 78), control1: pt(44, 96), control2: pt(63, 78))
        back.addLine(to: pt(194, 78))
        back.addCurve(to: pt(235, 99), control1: pt(211, 78), control2: pt(224, 86))
        back.addLine(to: pt(254, 120))
        back.addCurve(to: pt(285, 134), control1: pt(262, 129), control2: pt(273, 134))
        back.addLine(to: pt(425, 134))
        back.addCurve(to: pt(468, 177), control1: pt(449, 134), control2: pt(468, 153))
        back.addLine(to: pt(468, 396))
        back.addCurve(to: pt(421, 442), control1: pt(468, 422), control2: pt(447, 442))
        back.addLine(to: pt(91, 442))
        back.addCurve(to: pt(44, 396), control1: pt(65, 442), control2: pt(44, 422))
        back.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 14 * scale, color: cgColor(0x000000, 0.34))
        ctx.addPath(back)
        ctx.setFillColor(cgColor(0x92400E))
        ctx.fillPath()
        ctx.restoreGState()
        gradientFill(back, [cgColor(0xD97706), cgColor(0x92400E)], locations: [0, 1], from: pt(256, 76), to: pt(256, 220))

        // Paper edge peeking above the front pocket.
        let paper = roundedRect(64, 126, 384, 36, 12)
        ctx.addPath(paper)
        ctx.setFillColor(cgColor(0xFEF3C7, 0.35))
        ctx.fillPath()

        // Front pocket (rich Holen Amber gradient).
        let front = roundedRect(44, 142, 424, 300, 34)
        gradientFill(front, [cgColor(0xF59E0B), cgColor(0xD97706), cgColor(0xB45309)], locations: [0, 0.52, 1], from: pt(256, 138), to: pt(256, 444))

        // Top specular sheen, clipped inside the front pocket.
        let sheen = roundedRect(44, 142, 424, 44, 22)
        ctx.saveGState()
        ctx.addPath(front)
        ctx.clip()
        ctx.addPath(sheen)
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [cgColor(0xFEF3C7, 0.55), cgColor(0xFEF3C7, 0)] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: pt(256, 142), end: pt(256, 186), options: [])
        }
        ctx.restoreGState()

        // Inner rim stroke.
        ctx.addPath(roundedRect(45, 143, 422, 298, 33))
        ctx.setStrokeColor(cgColor(0xFDE68A, 0.28))
        ctx.setLineWidth(2 * scale)
        ctx.strokePath()

        // The complete needle: exact Figma path, white, soft brown shadow.
        let needle = CGMutablePath()
        needle.move(to: npt(79.8618, 0))
        needle.addCurve(to: npt(83.4165, 8.125), control1: npt(82.147, 0), control2: npt(82.9087, 2.53907))
        needle.addLine(to: npt(88.2407, 81.2499))
        needle.addCurve(to: npt(95.604, 83.789), control1: npt(88.7485, 88.3593), control2: npt(92.3032, 89.6288))
        needle.addLine(to: npt(110.077, 59.414))
        needle.addCurve(to: npt(113.885, 61.4453), control1: npt(111.854, 56.3671), control2: npt(115.155, 58.1445))
        needle.addLine(to: npt(104.237, 89.3749))
        needle.addCurve(to: npt(110.331, 94.9609), control1: npt(102.459, 94.7069), control2: npt(104.998, 97.246))
        needle.addLine(to: npt(155.526, 74.1406))
        needle.addCurve(to: npt(158.065, 79.2187), control1: npt(159.334, 72.3632), control2: npt(161.366, 76.4257))
        needle.addLine(to: npt(90.5259, 137.109))
        needle.addCurve(to: npt(69.1978, 137.109), control1: npt(83.6704, 142.949), control2: npt(76.0532, 142.949))
        needle.addLine(to: npt(1.65876, 79.2187))
        needle.addCurve(to: npt(4.19782, 74.1406), control1: npt(-1.64201, 76.4257), control2: npt(0.389234, 72.3632))
        needle.addLine(to: npt(49.3931, 94.9609))
        needle.addCurve(to: npt(55.4868, 89.3749), control1: npt(54.7251, 97.246), control2: npt(57.2642, 94.7069))
        needle.addLine(to: npt(45.8384, 61.4453))
        needle.addCurve(to: npt(49.647, 59.414), control1: npt(44.5689, 58.1445), control2: npt(47.8697, 56.3671))
        needle.addLine(to: npt(64.1196, 83.789))
        needle.addCurve(to: npt(71.4829, 81.2499), control1: npt(67.4204, 89.6288), control2: npt(70.9751, 88.3593))
        needle.addLine(to: npt(76.3071, 8.125))
        needle.addCurve(to: npt(79.8618, 0), control1: npt(76.8149, 2.53907), control2: npt(77.5766, 0))
        needle.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3 * scale), blur: 4 * scale, color: cgColor(0x78350F, 0.42))
        ctx.addPath(needle)
        ctx.setFillColor(cgColor(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 512, height: 512))
    }

    /// Backs up `com.apple.dock.plist` + original Downloads entry, swaps only the Downloads entry to `recentDirectory`,
    /// preserving the user's Dock view style and Date Added sort order, and restarts the Dock
    /// (with a bounded post-restart verify/rewrite retry, see `commitEnable`).
    ///
    /// Idempotent and self-repairing: an intact swap is a no-op, a missing
    /// state file adopts the existing Recent tile instead of duplicating
    /// it, duplicates collapse to one, and the original Downloads entry
    /// is recovered from state (or, only when state was lost entirely,
    /// from the full backup) so disable can always restore it.
    ///
    /// Stamps the Holen folder icon onto the Recent folder so the Dock
    /// tile shows it in front (see `applyHolenFolderIcon`).
    @discardableResult
    public func enable() throws -> DockSwapMetadata {
        try FileManager.default.createDirectory(at: recentDirectory, withIntermediateDirectories: true)
        folderIconApplier(recentDirectory)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        let priorState = loadState()
        let items = try backend.readPersistentOthers()
        let recentPaths = candidateRecentPaths(state: priorState)
        let recentIndexes = findTileIndexes(in: items, matchingDirectoryPaths: recentPaths)
        var foundDownloadsIndex = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)
        if let found = foundDownloadsIndex, recentIndexes.contains(found) { foundDownloadsIndex = nil }
        let downloadsIndex = foundDownloadsIndex

        if !recentIndexes.isEmpty {
            // A Recent tile already sits in the Dock next to a separate
            // Downloads stack, with no active Holen swap: that tile is
            // the user's own. Never touch the Dock in that case.
            if downloadsIndex != nil && priorState?.isActive != true {
                throw DockStackError.recentTileAlreadyExists
            }

            let first = recentIndexes[0]
            let existingTile = items[first]
            let currentDownloadsTile = downloadsIndex.map { items[$0] }
            let recoveredOriginal = recoveredOriginalTile(state: priorState, currentDownloadsTile: currentDownloadsTile, allowBackup: priorState == nil)
            // If the user re-added their own Downloads stack while the
            // swap was active, that stack now stands on its own: turning
            // the feature off must remove the Recent tile, not recreate
            // a second Downloads stack from the saved entry.
            let addedNewTile = downloadsIndex != nil || recoveredOriginal == nil
            let originalEntryData = downloadsIndex != nil ? nil : recoveredOriginal.flatMap { try? plistData(for: $0) }
            let state = DockSwapMetadata(
                isActive: true,
                addedNewTile: addedNewTile,
                recentFolderPath: recentDirectory.path,
                originalEntryPlistData: originalEntryData,
                fullBackupPath: priorState?.fullBackupPath ?? fullBackupURL.path,
                swappedEntryPlistData: try plistData(for: existingTile)
            )

            let priorPath = priorState?.recentFolderPath ?? recentDirectory.path
            let pathIsCurrent = canonicalDirPath(URL(fileURLWithPath: priorPath)) == canonicalDirPath(recentDirectory)
            let arrangement = (existingTile["tile-data"] as? [String: Any])?["arrangement"] as? Int
            // A tile written by an older build may still say "Recent
            // Downloads", use Stack display, or carry the original
            // Downloads tile's GUID (the Dock caches icons by GUID, so
            // an inherited GUID keeps showing the Downloads icon):
            // rewrite Holen's own active swap to the "Holen" label in
            // Folder display with a fresh GUID. An adopted tile with no
            // state is the user's own and is kept unless it already
            // wears our label at our folder (a leftover from an
            // uninstalled older build), which we adopt and normalize.
            let existingLabel = (existingTile["tile-data"] as? [String: Any])?["file-label"] as? String
            let existingDisplay = (existingTile["tile-data"] as? [String: Any])?["displayas"] as? Int
            let existingGUID = Self.int64Value(existingTile["GUID"])
            let originalGUID = recoveredOriginal.flatMap { Self.int64Value($0["GUID"]) }
            let guidInheritedFromDownloads = existingGUID != nil && existingGUID == originalGUID
            // A legacy tile matched by an old folder path (e.g. from
            // before the support-folder rename) must be rewritten
            // onto the current Recent folder, not just adopted.
            let existingTilePath = (((existingTile["tile-data"] as? [String: Any])?["file-data"] as? [String: Any])?["_CFURLString"] as? String)
                .map { canonicalDirPath(URL(string: $0) ?? URL(fileURLWithPath: $0)) }
            let tilePointsElsewhere = existingTilePath != nil && existingTilePath != canonicalDirPath(recentDirectory)
            let needsRewrite = recentIndexes.count > 1 || !pathIsCurrent || tilePointsElsewhere || (priorState == nil && arrangement != 2)
                || guidInheritedFromDownloads
                || (priorState == nil && existingLabel == Self.tileLabel)
                || (priorState?.isActive == true && (existingLabel != Self.tileLabel || existingDisplay != Self.folderDisplayValue))

            if !needsRewrite {
                if priorState?.isActive == true, downloadsIndex == nil {
                    return priorState!
                }
                try saveState(state)
                return state
            }

            if priorState?.isActive != true {
                try backend.exportFullBackup(to: fullBackupURL)
            }
            let newTile = try makeHolenTile(preservingStyleFrom: existingTile)
            var newItems = items
            newItems[first] = newTile
            for index in recentIndexes.dropFirst().reversed() {
                newItems.remove(at: index)
            }
            let newState = DockSwapMetadata(
                isActive: true,
                addedNewTile: addedNewTile,
                recentFolderPath: recentDirectory.path,
                originalEntryPlistData: originalEntryData,
                fullBackupPath: fullBackupURL.path,
                swappedEntryPlistData: try plistData(for: newTile)
            )
            try commitEnable(newItems: newItems, state: newState, priorState: priorState, originalItems: items)
            return newState
        }

        // No Recent tile: swap the Downloads tile in place, or add one
        // when the user has no Downloads stack. When the swap was active
        // but its tile was removed, the saved original entry (if any) is
        // preserved so a later disable still restores the stack.
        let currentDownloadsTile = downloadsIndex.map { items[$0] }
        let recoveredOriginal = recoveredOriginalTile(state: priorState, currentDownloadsTile: currentDownloadsTile, allowBackup: false)
        let addedNewTile = recoveredOriginal == nil
        let newTile = try makeHolenTile(preservingStyleFrom: currentDownloadsTile)

        if priorState?.isActive != true {
            try backend.exportFullBackup(to: fullBackupURL)
        }
        let state = DockSwapMetadata(
            isActive: true,
            addedNewTile: addedNewTile,
            recentFolderPath: recentDirectory.path,
            originalEntryPlistData: recoveredOriginal.flatMap { try? plistData(for: $0) },
            fullBackupPath: fullBackupURL.path,
            swappedEntryPlistData: try plistData(for: newTile)
        )
        var newItems = items
        if let downloadsIndex {
            newItems[downloadsIndex] = newTile
        } else {
            newItems.append(newTile)
        }
        try commitEnable(newItems: newItems, state: state, priorState: priorState, originalItems: items)
        return state
    }

    /// Merges a disable rewrite into the *current* Dock items for a
    /// retry: every tile identical to Holen's swapped tile is removed,
    /// or the first such slot is replaced with the restored original.
    /// Unrelated tiles in `current` are preserved exactly.
    private func mergedDisableItems(current: [[String: Any]], swappedTile: [String: Any], restoredTile: [String: Any]?) -> [[String: Any]] {
        var result = current
        let swappedIndexes = result.indices.filter { isSameTile(result[$0], swappedTile) }
        guard let first = swappedIndexes.first else { return result }
        if let restoredTile {
            result[first] = restoredTile
            for index in swappedIndexes.dropFirst().reversed() {
                result.remove(at: index)
            }
        } else {
            for index in swappedIndexes.reversed() {
                result.remove(at: index)
            }
        }
        return result
    }

    /// Restores ONLY the saved original Downloads tile (or removes the added tile), preserving any unrelated
    /// Dock changes made while Holen was active. If the user altered/removed the tile themselves, leaves the Dock untouched.
    /// The restore is verified after the Dock restart with bounded
    /// rewrite/retry, mirroring `commitEnable` (see inline notes).
    @discardableResult
    public func disable() throws -> DockDisableOutcome {
        guard var state = loadState(), state.isActive else {
            return .alreadyInactive
        }

        let items = try backend.readPersistentOthers()
        let recentPaths = candidateRecentPaths(state: state)
        let recentIndexes = findTileIndexes(in: items, matchingDirectoryPaths: recentPaths)
        guard let holenIdx = recentIndexes.first else {
            // User already removed or changed the Downloads tile themselves: do not touch the Dock.
            state.isActive = false
            try saveState(state)
            return .leftUntouchedUserModified
        }

        guard let swappedData = state.swappedEntryPlistData,
              let swappedTile = try PropertyListSerialization.propertyList(from: swappedData, format: nil) as? [String: Any],
              isSameTile(items[holenIdx], swappedTile) else {
            state.isActive = false
            try saveState(state)
            return .leftUntouchedUserModified
        }

        // If the user re-added their own Downloads stack while the swap
        // was active, removing the Recent tile preserves it; restoring
        // the saved entry would duplicate the stack.
        let downloadsTile = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)
        let downloadsElsewhere = downloadsTile.map { $0 != holenIdx } ?? false

        var newItems = items
        // Collapse any exact duplicate copies of Holen's tile (all but
        // the first); a differently-styled duplicate is the user's and stays.
        let duplicateIndexes = recentIndexes.dropFirst().filter { isSameTile(items[$0], swappedTile) }
        for index in duplicateIndexes.reversed() {
            newItems.remove(at: index)
        }

        let outcome: DockDisableOutcome
        var restoredTileForVerify: [String: Any]?
        if state.addedNewTile || downloadsElsewhere {
            newItems.remove(at: holenIdx)
            outcome = .removedAddedTile
        } else if let data = state.originalEntryPlistData,
                  let restoredTile = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            newItems[holenIdx] = restoredTile
            restoredTileForVerify = restoredTile
            outcome = .restoredOriginal
        } else {
            newItems.remove(at: holenIdx)
            outcome = .removedAddedTile
        }

        // Mirrors commitEnable's restart race handling (live QA:
        // disable reverted on 1 of 4 runs when the outgoing Dock
        // wrote its stale tiles back over the restore). The write is
        // verified before the restart, the Dock settles (new PID)
        // after it, and the result is read back: the swapped tile
        // must be gone and, for a restore, the original tile present.
        // A reverted write is merged into the current items and
        // retried, bounded by maxRestartAttempts. State is marked
        // inactive only after a verified post-restart readback; any
        // failure leaves it active so the user can retry disable.
        func disableIsVerified(in items: [[String: Any]]) -> Bool {
            if items.contains(where: { isSameTile($0, swappedTile) }) { return false }
            if outcome == .restoredOriginal, let restoredTileForVerify {
                return items.contains { isSameTile($0, restoredTileForVerify) }
            }
            return true
        }

        var itemsToWrite = newItems
        var attempt = 0
        while attempt < maxRestartAttempts {
            attempt += 1
            try backend.writePersistentOthers(itemsToWrite)
            let preRestart = try backend.readPersistentOthers()
            guard disableIsVerified(in: preRestart) else {
                throw DockStackError.invalidDockPreferences
            }
            if adoptionGraceBeforeRestart > 0 {
                Thread.sleep(forTimeInterval: adoptionGraceBeforeRestart)
            }
            let pidsBeforeRestart = dockProcessIDSetProvider()
            restartDockHandler()
            settleAfterRestartHandler(pidsBeforeRestart)

            let postRestart: [[String: Any]]
            do {
                postRestart = try backend.readPersistentOthers()
            } catch {
                if attempt >= maxRestartAttempts { throw error }
                itemsToWrite = newItems
                continue
            }
            if disableIsVerified(in: postRestart) {
                state.isActive = false
                try saveState(state)
                return outcome
            }
            itemsToWrite = mergedDisableItems(
                current: postRestart,
                swappedTile: swappedTile,
                restoredTile: outcome == .restoredOriginal ? restoredTileForVerify : nil
            )
        }
        throw DockStackError.invalidDockPreferences
    }

    /// Uninstall cleanup: removes every Holen Recent tile (current
    /// and legacy paths, however the Dock has rewritten them) and
    /// restores the original Downloads tile when one was saved
    /// (swap state first, then the full-Dock backup). If no original
    /// Downloads tile existed, Holen's tile is simply removed. Unlike
    /// `disable()` there is no "user modified it, leave it" guard:
    /// the user asked to uninstall, and any tile still pointing at
    /// Holen's own Recent folder would be a dead tile once the
    /// support folder is deleted. Works with no state file at all
    /// (legacy leftovers from older builds). Retries across Dock
    /// restarts like `disable()`.
    @discardableResult
    public func disableForUninstall() throws -> DockDisableOutcome {
        let loadedState = loadState()
        let items = try backend.readPersistentOthers()
        let paths = candidateRecentPaths(state: loadedState)
        let oursIndexes = findTileIndexes(in: items, matchingDirectoryPaths: paths)
        guard !oursIndexes.isEmpty else {
            if var state = loadedState, state.isActive {
                state.isActive = false
                try? saveState(state)
                removeLegacyStateFiles()
                return .leftUntouchedUserModified
            }
            return .alreadyInactive
        }

        let downloadsIndex = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path)
        let downloadsElsewhere = downloadsIndex.map { !oursIndexes.contains($0) } ?? false

        var originalTile: [String: Any]?
        if !downloadsElsewhere {
            if let data = loadedState?.originalEntryPlistData,
               let tile = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                originalTile = tile
            }
            if originalTile == nil {
                originalTile = originalTileFromBackup(state: loadedState)
            }
        }

        func isOurs(_ item: [String: Any]) -> Bool {
            !findTileIndexes(in: [item], matchingDirectoryPaths: paths).isEmpty
        }
        func mergedForcedItems(current: [[String: Any]]) -> [[String: Any]] {
            var result = current.filter { !isOurs($0) }
            if let originalTile {
                // Restore where the first Holen tile sat; if none is
                // present in `current` (already removed), append at
                // the end, next to the Trash, where Downloads lives.
                if let firstOurs = current.firstIndex(where: isOurs) {
                    let keepBefore = current[..<firstOurs].filter { !isOurs($0) }.count
                    result.insert(originalTile, at: min(keepBefore, result.count))
                } else {
                    result.append(originalTile)
                }
            }
            return result
        }

        func forcedVerified(in current: [[String: Any]]) -> Bool {
            if !findTileIndexes(in: current, matchingDirectoryPaths: paths).isEmpty { return false }
            if let originalTile {
                return current.contains { isSameTile($0, originalTile) }
            }
            return true
        }

        let outcome: DockDisableOutcome = originalTile != nil ? .restoredOriginal : .removedAddedTile
        var itemsToWrite = mergedForcedItems(current: items)
        var attempt = 0
        while attempt < maxRestartAttempts {
            attempt += 1
            try backend.writePersistentOthers(itemsToWrite)
            let preRestart = try backend.readPersistentOthers()
            guard forcedVerified(in: preRestart) else {
                throw DockStackError.invalidDockPreferences
            }
            if adoptionGraceBeforeRestart > 0 {
                Thread.sleep(forTimeInterval: adoptionGraceBeforeRestart)
            }
            let pidsBeforeRestart = dockProcessIDSetProvider()
            restartDockHandler()
            settleAfterRestartHandler(pidsBeforeRestart)

            let postRestart: [[String: Any]]
            do {
                postRestart = try backend.readPersistentOthers()
            } catch {
                if attempt >= maxRestartAttempts { throw error }
                itemsToWrite = mergedForcedItems(current: items)
                continue
            }
            if forcedVerified(in: postRestart) {
                var state = loadedState ?? DockSwapMetadata(
                    isActive: false,
                    addedNewTile: true,
                    recentFolderPath: recentDirectory.path,
                    originalEntryPlistData: nil,
                    fullBackupPath: fullBackupURL.path
                )
                state.isActive = false
                try? saveState(state)
                removeLegacyStateFiles()
                return outcome
            }
            itemsToWrite = mergedForcedItems(current: postRestart)
        }
        throw DockStackError.invalidDockPreferences
    }

    // MARK: - Tile Helpers

    private func makeHolenTile(preservingStyleFrom existing: [String: Any]?) throws -> [String: Any] {
        var tile = existing ?? [:]
        tile["tile-type"] = "directory-tile"
        // Always mint a fresh GUID: the Dock caches tile icons by GUID,
        // so reusing the Downloads tile's GUID (proven live 18 Dec 2026)
        // makes this tile keep serving the cached blue Downloads folder
        // icon even though it points at the Recent folder, which wears
        // the amber Holen folder icon.
        tile["GUID"] = Int64.random(in: 1...Int64.max)

        var tileData = (tile["tile-data"] as? [String: Any]) ?? [:]
        let recentURL = recentDirectory.standardizedFileURL
        let urlString = recentURL.absoluteString.hasSuffix("/") ? recentURL.absoluteString : recentURL.absoluteString + "/"
        tileData["file-data"] = [
            "_CFURLString": urlString,
            "_CFURLStringType": 15
        ]
        guard let bookmark = bookmarkBuilder(recentURL) else { throw DockStackError.bookmarkCreationFailed(recentURL.path) }
        tileData["book"] = bookmark
        tileData["file-label"] = Self.tileLabel
        // Date Added (2) is the feature's promise, so it is set outright.
        // Display is forced to Folder: in Stack mode the Dock puts the
        // newest file's icon in front of the tile (a random ZIP or PDF),
        // but Holen's own folder icon must stay in front instead.
        // Verified live on macOS 26 (17 Dec 2026): displayas 1 renders
        // the folder icon in front; 0 is Stack (newest file in front).
        // The show-as popup style is preserved from the original tile.
        tileData["arrangement"] = 2
        tileData["displayas"] = 1 // Folder: Holen icon always in front
        if tileData["showas"] == nil {
            tileData["showas"] = 1 // Fan
        }
        tile["tile-data"] = tileData
        return tile
    }

    private func findTileIndex(in items: [[String: Any]], matchingDirectoryPath targetPath: String) -> Int? {
        findTileIndexes(in: items, matchingDirectoryPaths: [targetPath]).first
    }

    private func findTileIndexes(in items: [[String: Any]], matchingDirectoryPaths targetPaths: [String]) -> [Int] {
        let targets = Set(targetPaths.map { canonicalDirPath(URL(fileURLWithPath: $0)) })
        return items.indices.filter { index in
            let item = items[index]
            guard (item["tile-type"] as? String) == "directory-tile",
                  let tileData = item["tile-data"] as? [String: Any] else {
                return false
            }
            if let fileData = tileData["file-data"] as? [String: Any],
               let rawString = fileData["_CFURLString"] as? String {
                let url = URL(string: rawString) ?? URL(fileURLWithPath: rawString)
                if targets.contains(canonicalDirPath(url)) { return true }
            }
            // Fall back to the bookmark: Dock may rewrite or drop the
            // path string, but the resolved bookmark still identifies
            // the folder the tile points at.
            if let book = tileData["book"] as? Data {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: book, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
                   targets.contains(canonicalDirPath(resolved)) {
                    return true
                }
            }
            return false
        }
    }

    /// Tile identity for restore. The Dock rewrites bookmark bytes and
    /// folder modification dates on its own as contents change, and may
    /// reformat the path string, so those are normalized away. Any real
    /// change (label, path, arrangement, display style) still counts as
    /// user-modified and is left untouched.
    private func isSameTile(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        canonicalTile(lhs).isEqual(canonicalTile(rhs))
    }

    private func canonicalTile(_ tile: [String: Any]) -> NSDictionary {
        var copy = tile
        // The Dock rewrites every directory tile on save: it adds its
        // own managed keys (`file-type`, `is-beta`,
        // `preferreditemsize`, mod dates, fresh bookmark bytes) and
        // renumbers the GUID (our random Int64 becomes its own small
        // int). Proven live 18 Dec 2026: without stripping these, no
        // tile the Dock has touched ever matches the tile we wrote,
        // so disable left it behind as "user-modified". Identity is
        // therefore path + label + arrangement/display/show style.
        copy.removeValue(forKey: "GUID")
        if var tileData = copy["tile-data"] as? [String: Any] {
            let book = tileData["book"] as? Data
            tileData.removeValue(forKey: "book")
            tileData.removeValue(forKey: "parent-mod-date")
            tileData.removeValue(forKey: "file-mod-date")
            tileData.removeValue(forKey: "file-type")
            tileData.removeValue(forKey: "is-beta")
            tileData.removeValue(forKey: "preferreditemsize")
            var fileData = (tileData["file-data"] as? [String: Any]) ?? [:]
            if let rawString = fileData["_CFURLString"] as? String {
                let url = URL(string: rawString) ?? URL(fileURLWithPath: rawString)
                fileData["_CFURLString"] = canonicalDirPath(url)
            } else if let book {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: book, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                    fileData["_CFURLString"] = canonicalDirPath(resolved)
                }
            }
            if fileData["_CFURLString"] != nil, fileData["_CFURLStringType"] == nil {
                fileData["_CFURLStringType"] = 15
            }
            tileData["file-data"] = fileData
            copy["tile-data"] = tileData
        }
        return NSDictionary(dictionary: copy)
    }

    private func canonicalDirPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    /// Merges the intended Recent tile into the *current* Dock items
    /// for a retry: replaces the first Recent tile (collapsing any
    /// duplicates), else swaps the Downloads tile in place, else
    /// appends. Unrelated tiles in `current` are preserved exactly.
    private func mergedEnableItems(current: [[String: Any]], desiredTile: [String: Any]) -> [[String: Any]] {
        var result = current
        let recentIndexes = findTileIndexes(in: result, matchingDirectoryPaths: [recentDirectory.path])
        if let first = recentIndexes.first {
            result[first] = desiredTile
            for index in recentIndexes.dropFirst().reversed() {
                result.remove(at: index)
            }
            return result
        }
        if let downloadsIndex = findTileIndex(in: result, matchingDirectoryPath: downloadsDirectory.path) {
            result[downloadsIndex] = desiredTile
        } else {
            result.append(desiredTile)
        }
        return result
    }

    /// Writes the new Dock value and state as one commit: state is saved
    /// first (so a crash cannot leave a tile with no restore info), the
    /// write is verified by reading back exactly one Recent tile, and
    /// the Dock restarts only after a verified write.
    ///
    /// Live QA (17 Dec 2026) caught a restart race: the outgoing Dock
    /// process writes its stale in-memory `persistent-others` back over
    /// the fresh write as it dies, so the pre-restart readback alone
    /// does not prove the tile stuck. After each restart this therefore
    /// settles (waits for the new Dock PID), reads back again, and if
    /// the tile was reverted, rewrites it merged into the current items
    /// and restarts once more, bounded by `maxRestartAttempts`.
    /// A write/readback failure before any restart rolls preferences
    /// and state back immediately; exhausting the retries does the
    /// same and throws.
    private func commitEnable(newItems: [[String: Any]], state: DockSwapMetadata, priorState: DockSwapMetadata?, originalItems: [[String: Any]]) throws {
        guard let desiredIndex = findTileIndex(in: newItems, matchingDirectoryPath: recentDirectory.path) else {
            throw DockStackError.invalidDockPreferences
        }
        let desiredTile = newItems[desiredIndex]
        try saveState(state)

        func rollback() {
            try? backend.writePersistentOthers(originalItems)
            if let priorState {
                try? saveState(priorState)
            } else {
                try? removeState()
            }
        }

        var itemsToWrite = newItems
        var attempt = 0
        while attempt < maxRestartAttempts {
            attempt += 1
            do {
                try backend.writePersistentOthers(itemsToWrite)
                let readback = try backend.readPersistentOthers()
                guard findTileIndexes(in: readback, matchingDirectoryPaths: [recentDirectory.path]).count == 1 else {
                    throw DockStackError.invalidDockPreferences
                }
            } catch {
                rollback()
                throw error
            }

            if adoptionGraceBeforeRestart > 0 {
                Thread.sleep(forTimeInterval: adoptionGraceBeforeRestart)
            }
            let pidsBeforeRestart = dockProcessIDSetProvider()
            restartDockHandler()
            settleAfterRestartHandler(pidsBeforeRestart)

            let postRestart: [[String: Any]]
            do {
                postRestart = try backend.readPersistentOthers()
            } catch {
                if attempt >= maxRestartAttempts {
                    rollback()
                    throw error
                }
                itemsToWrite = newItems
                continue
            }
            if findTileIndexes(in: postRestart, matchingDirectoryPaths: [recentDirectory.path]).count == 1 {
                return
            }
            // The outgoing Dock overwrote the write with its stale
            // tiles. Rewrite merged into what the Dock holds now and
            // restart again, while attempts remain.
            itemsToWrite = mergedEnableItems(current: postRestart, desiredTile: desiredTile)
        }
        rollback()
        throw DockStackError.invalidDockPreferences
    }

    /// The Downloads tile to restore on disable. A tile currently in
    /// the Dock wins; an active swap's saved entry is authoritative
    /// (including "there was none"); the full backup is consulted only
    /// when the caller allows it, i.e. the state file was lost entirely.
    /// An inactive swap's saved entry is history, not a promise: when
    /// it turned off, the original was already restored (or the user
    /// removed Downloads themselves), so a later enable with no
    /// Downloads tile in the Dock must not resurrect the stale entry.
    private func recoveredOriginalTile(state: DockSwapMetadata?, currentDownloadsTile: [String: Any]?, allowBackup: Bool) -> [String: Any]? {
        if let currentDownloadsTile { return currentDownloadsTile }
        if let state, state.isActive {
            if let data = state.originalEntryPlistData,
               let tile = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                return tile
            }
            return nil
        }
        guard allowBackup else { return nil }
        return originalTileFromBackup(state: state)
    }

    /// Every folder path an older build's Recent tile may point at:
    /// the current support folder, a saved state's path, and the
    /// legacy support/recent folder name combinations from before
    /// the Holen rename (`Stow/Recent Downloads`, `Stow/Stow`,
    /// `Holen/Recent Downloads`). Tiles at these paths are Holen's
    /// own leftovers and must be adopted on enable / removed on
    /// uninstall instead of being stranded.
    private func candidateRecentPaths(state: DockSwapMetadata?) -> [String] {
        var paths = [recentDirectory.path]
        if let state { paths.append(state.recentFolderPath) }
        let parent = supportDirectory.deletingLastPathComponent()
        for supportName in ["Holen", "Stow"] {
            for folderName in ["Holen", "Recent Downloads"] {
                paths.append(
                    parent.appendingPathComponent(supportName, isDirectory: true)
                        .appendingPathComponent(folderName, isDirectory: true).path
                )
            }
        }
        return paths
    }

    /// Backup plist locations to consult for the original Downloads
    /// tile, current first, then legacy support folders.
    private func backupCandidateURLs(state: DockSwapMetadata?) -> [URL] {
        var urls: [URL] = []
        if let state { urls.append(URL(fileURLWithPath: state.fullBackupPath)) }
        urls.append(fullBackupURL)
        let parent = supportDirectory.deletingLastPathComponent()
        for supportName in ["Holen", "Stow"] {
            urls.append(
                parent.appendingPathComponent(supportName, isDirectory: true)
                    .appendingPathComponent("com.apple.dock.backup.plist")
            )
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    private func originalTileFromBackup(state: DockSwapMetadata?) -> [String: Any]? {
        for url in backupCandidateURLs(state: state) {
            guard let data = try? Data(contentsOf: url),
                  let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let items = root["persistent-others"] as? [[String: Any]],
                  let index = findTileIndex(in: items, matchingDirectoryPath: downloadsDirectory.path) else {
                continue
            }
            return items[index]
        }
        return nil
    }

    private func plistData(for tile: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: tile, format: .binary, options: 0)
    }

    private func removeState() throws {
        if FileManager.default.fileExists(atPath: stateURL.path) {
            try FileManager.default.removeItem(at: stateURL)
        }
    }

    private func decodeState(at url: URL) -> DockSwapMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DockSwapMetadata.self, from: data)
    }

    /// Current state file first, then legacy support folders: a swap
    /// created before the Holen rename kept its state under the old
    /// support folder, and losing it would strand its Dock tile.
    private func loadState() -> DockSwapMetadata? {
        if let state = decodeState(at: stateURL) { return state }
        let parent = supportDirectory.deletingLastPathComponent()
        for supportName in ["Stow", "Holen"] {
            let url = parent.appendingPathComponent(supportName, isDirectory: true)
                .appendingPathComponent("dock-swap-state.json")
            if url.path != stateURL.path, let state = decodeState(at: url) {
                return state
            }
        }
        return nil
    }

    /// Best-effort removal of state files in legacy support folders
    /// after a successful forced cleanup, so a later launch cannot
    /// resurrect a stale active swap from them.
    private func removeLegacyStateFiles() {
        let parent = supportDirectory.deletingLastPathComponent()
        for supportName in ["Stow", "Holen"] {
            let url = parent.appendingPathComponent(supportName, isDirectory: true)
                .appendingPathComponent("dock-swap-state.json")
            if url.path != stateURL.path {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func saveState(_ state: DockSwapMetadata) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
    }
}
