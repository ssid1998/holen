import Foundation

/// Opt-in DMG app installation: mounts read-only, copies top-level `.app`
/// bundles to the destination (e.g. `/Applications`), detaches cleanly.
/// An app is NEVER overwritten: destinations that already exist, and apps
/// whose bundle is currently running, are skipped and reported.
public enum DMGInstaller: Sendable {

    public enum InstallError: Error, Equatable {
        case hdiutilFailed(Int32)
        case noMountPoint
        case noAppFound
        case copyFailed(String)
    }

    public enum SkipReason: Equatable, Sendable {
        case alreadyInstalled
        case currentlyRunning
    }

    public struct Outcome: Sendable, Equatable {
        public var installed: [URL] = []
        public var skipped: [(appName: String, reason: SkipReason)] = []

        public static func == (lhs: Outcome, rhs: Outcome) -> Bool {
            lhs.installed == rhs.installed
                && lhs.skipped.count == rhs.skipped.count
                && zip(lhs.skipped, rhs.skipped).allSatisfy { $0.appName == $1.appName && $0.reason == $1.reason }
        }
    }

    /// Pure guard used before any copy: running apps win first, then an
    /// existing destination. Returns nil when copying is allowed.
    public static func skipReason(appBundleID: String?, destinationExists: Bool,
                                  isRunning: (String?) -> Bool) -> SkipReason? {
        if isRunning(appBundleID) { return .currentlyRunning }
        if destinationExists { return .alreadyInstalled }
        return nil
    }

    public static func installApps(fromDmg dmg: URL, to destination: URL,
                                   isAppRunning: @Sendable (String?) -> Bool = { _ in false }) throws -> Outcome {
        let fm = FileManager.default
        let mountPoint = try attachReadOnly(dmg)
        defer { detach(mountPoint) }

        let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
        let appBundles = try fm.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard !appBundles.isEmpty else { throw InstallError.noAppFound }

        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var outcome = Outcome()
        for appURL in appBundles {
            let dest = destination.appendingPathComponent(appURL.lastPathComponent, isDirectory: true)
            let bundleID = Bundle(url: appURL)?.bundleIdentifier
            if let reason = skipReason(appBundleID: bundleID, destinationExists: fm.fileExists(atPath: dest.path), isRunning: isAppRunning) {
                outcome.skipped.append((appName: appURL.lastPathComponent, reason: reason))
                continue
            }
            do {
                try fm.copyItem(at: appURL, to: dest)
                outcome.installed.append(dest)
            } catch {
                throw InstallError.copyFailed(error.localizedDescription)
            }
        }
        return outcome
    }

    private static func attachReadOnly(_ dmg: URL) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-plist", "-nobrowse", "-readonly", dmg.path]
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstallError.hdiutilFailed(process.terminationStatus)
        }
        guard let mountPoint = parseMountPoint(fromPlistData: data) else {
            throw InstallError.noMountPoint
        }
        return mountPoint
    }

    private static func detach(_ mountPoint: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPoint, "-force"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    static func parseMountPoint(fromPlistData data: Data) -> String? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        if let dict = obj as? [String: Any], let arr = dict["system-entities"] as? [[String: Any]] {
            for row in arr {
                if let mp = row["mount-point"] as? String { return mp }
            }
        }
        if let arr = obj as? [[String: Any]] {
            for row in arr {
                if let mp = row["mount-point"] as? String ?? row["MountPoint"] as? String { return mp }
            }
        }
        return nil
    }
}
