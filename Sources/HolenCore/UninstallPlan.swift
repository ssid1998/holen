import Foundation

/// Everything a Holen uninstall removes, and the detached shell script
/// that removes it after the app quits. The script only ever deletes
/// Holen's own app bundle and data locations — never the user's
/// Downloads folder or any other user files.
///
/// Browser extensions in Chromium browsers cannot be removed by other
/// software (Chrome/Brave only let the user remove them), so the
/// uninstall flow opens each connected browser's Extensions page for
/// that manual step; the Safari extension lives inside the app bundle
/// and is removed with it. The stable unpacked copy and Search's own
/// copy are deleted here.
public struct UninstallPlan: Equatable, Sendable {
    public var pathsToRemove: [URL]
    public var prefsDomain: String

    public init(pathsToRemove: [URL], prefsDomain: String) {
        self.pathsToRemove = pathsToRemove
        self.prefsDomain = prefsDomain
    }

    /// Builds the removal list under `home` (injected for tests).
    /// `searchExtensionsRoot` is Search's extensions folder; only
    /// subfolders whose manifest names the extension "Holen" are
    /// included. The app bundle (when given) is removed last.
    public static func make(
        home: URL,
        appBundleURL: URL?,
        supportFolderName: String,
        searchExtensionsRoot: URL,
        bundleID: String,
        legacySupportFolderNames: [String] = []
    ) -> UninstallPlan {
        var paths: [URL] = []
        func add(_ url: URL) {
            if !paths.contains(url) { paths.append(url) }
        }
        let library = home.appendingPathComponent("Library", isDirectory: true)
        // App data: support folder (includes the stable Browser
        // Extension copy), caches, storages, saved state, prefs file.
        add(library.appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(supportFolderName, isDirectory: true))
        // Data folders left by older builds under former support
        // folder names are Holen's own and go too.
        for legacyName in legacySupportFolderNames where legacyName != supportFolderName {
            add(library.appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent(legacyName, isDirectory: true))
        }
        add(library.appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true))
        add(library.appendingPathComponent("HTTPStorages", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true))
        add(library.appendingPathComponent("Saved Application State", isDirectory: true)
            .appendingPathComponent(bundleID + ".savedState", isDirectory: true))
        add(library.appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent(bundleID + ".plist"))
        // Finder Quick Action installed by the app.
        add(library.appendingPathComponent("Services", isDirectory: true)
            .appendingPathComponent("Open in Holen.workflow", isDirectory: true))
        // Search's own Holen extension copies.
        for folder in BundledExtension.holenExtensionFolders(in: searchExtensionsRoot) {
            add(folder)
        }
        // The app itself, last.
        if let appBundleURL, appBundleURL.pathExtension == "app" {
            add(appBundleURL)
        }
        return UninstallPlan(pathsToRemove: paths, prefsDomain: bundleID)
    }

    /// Detached cleanup script: waits briefly for the app to quit,
    /// removes every listed path, then deletes the preferences domain
    /// through `defaults` (never by hand, so no stale cached values).
    public var shellScript: String {
        var lines = ["#!/bin/sh", "sleep 2"]
        if !pathsToRemove.isEmpty {
            let quoted = pathsToRemove.map { Self.shQuote($0.path) }.joined(separator: " ")
            lines.append("rm -rf -- \(quoted)")
        }
        lines.append("defaults delete \(Self.shQuote(prefsDomain)) 2>/dev/null")
        lines.append("killall cfprefsd 2>/dev/null")
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    static func shQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
