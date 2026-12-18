import Foundation

/// Pure launch-location detection for the pre-onboarding
/// "Move Holen to Applications" safety screen. Holen launched from a
/// mounted DMG, an AppTranslocation path, or Downloads should run from
/// a stable installed location so permissions and default-app
/// registration stick (translocation also breaks default handlers).
public enum AppLaunchLocation {
    public enum Reason: Equatable, Sendable {
        /// Bundle under `/Volumes/...` (mounted disk image).
        case mountedVolume
        /// Bundle under an `AppTranslocation` directory.
        case appTranslocation
        /// Bundle anywhere under `~/Downloads`.
        case downloadsFolder
    }

    /// Why the bundle at `bundlePath` should be relocated before setup,
    /// or nil when it already runs from a stable location
    /// (`/Applications`, `~/Applications`, a dev build directory, ...).
    public static func relocationReason(bundlePath: String, homeDirectoryPath: String) -> Reason? {
        let path = normalized(bundlePath)
        let components = path.split(separator: "/").map(String.init)
        if components.contains("AppTranslocation") {
            return .appTranslocation
        }
        if path.hasPrefix("/Volumes/") {
            return .mountedVolume
        }
        let downloads = normalized(homeDirectoryPath) + "/Downloads"
        if path == downloads || path.hasPrefix(downloads + "/") {
            return .downloadsFolder
        }
        return nil
    }

    public static func needsRelocation(bundlePath: String, homeDirectoryPath: String) -> Bool {
        relocationReason(bundlePath: bundlePath, homeDirectoryPath: homeDirectoryPath) != nil
    }

    private static func normalized(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

/// Copies the running app bundle into `/Applications` (staged swap so an
/// existing install is replaced cleanly) for the relocation screen.
/// The source bundle is never modified or removed; launching the
/// installed copy and quitting this copy is the caller's job.
public enum AppRelocator {
    /// Installed location for the running bundle:
    /// `/Applications/<BundleName>.app`.
    public static var defaultDestination: URL {
        URL(fileURLWithPath: "/Applications", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleURL.lastPathComponent)
    }

    /// Copies `source` next to `destination` under a staging name, then
    /// swaps it in, replacing any existing installed copy. Throws
    /// (leaving the source bundle untouched, staging removed) when
    /// the destination folder is not writable or the copy fails.
    public static func moveBundle(at source: URL, to destination: URL, fileManager: FileManager = .default) throws {
        let sourcePath = source.standardizedFileURL.path
        let destinationPath = destination.standardizedFileURL.path
        guard sourcePath != destinationPath else { return }
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        try fileManager.copyItem(at: source, to: staging)
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }
}