import AppKit
import HolenCore
import HolenAppSupport
import SwiftUI

/// IDM's three pop-ups: "Download File Info" before a download, a progress window while it runs,
/// and "Download complete" at the end. They are AppKit windows so the local server can open them
/// even when the main window is closed.
@MainActor @Observable
final class Popups {
    @ObservationIgnored let manager: DownloadManager
    /// Same defaults suite as Settings/MainView (isolated test instances use
    /// their own suite, so standard defaults would read stale values there).
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private var windows: [String: NSWindow] = [:]
    @ObservationIgnored private var resizeObserverTokens: [String: NSObjectProtocol] = [:]

    static let askBeforeDownloadKey = "showDownloadFileInfo"
    static let showProgressKey = "showProgressWindow"
    static let showCompleteKey = "showDownloadComplete"

    init(manager: DownloadManager, defaults: UserDefaults = .standard) {
        self.manager = manager
        self.defaults = defaults
        defaults.register(defaults: [Self.askBeforeDownloadKey: true, Self.showProgressKey: true, Self.showCompleteKey: true])
    }

    func confirm(_ request: IncomingDownload) {
        let draft = DownloadDraft(request: request, directory: manager.downloadDirectory)
        guard defaults.bool(forKey: Self.askBeforeDownloadKey) else {
            Task { await draft.load(using: manager); start(draft, now: true) }
            return
        }
        let key = "confirm-\(UUID().uuidString)"
        present(key: key, title: "Download File Info", resizable: false, floating: true) {
            DownloadInfoView(draft: draft) { [weak self] now in
                self?.close(key)
                self?.start(draft, now: now)
            } cancel: { [weak self] in
                self?.close(key)
            }
            .environment(self.manager)
        }
    }

    /// "Start Download" and "Download Later" both land here.
    func start(_ draft: DownloadDraft, now: Bool) {
        let note = draft.note.isEmpty ? nil : draft.note
        let download: Download
        switch draft.request {
        case .direct(let url, let referrer, _, let headers, let sourceApp, let tag):
            download = manager.add(url: url, referrer: referrer, fileName: draft.fileName, headers: headers,
                                   directory: draft.directory, note: note, sourceApp: sourceApp, tag: tag, start: now)
        case .media(let page, let optionID, _):
            download = manager.addMedia(page: page, optionID: optionID, fileName: draft.fileName,
                                        directory: draft.directory, note: note, start: now)
        }
        if now, defaults.bool(forKey: Self.showProgressKey) { showProgress(download.id) }
    }

    func showProgress(_ id: UUID) {
        let key = "progress-\(id.uuidString)"
        if let window = windows[key] { return focus(window) }
        // Floating like the other pop-ups: Holen runs in the menu bar, so a normal
        // window opened from a browser download would sit behind the browser.
        present(key: key, title: "Holen", resizable: false, floating: true) {
            DownloadProgressView(id: id) { [weak self] title in
                self?.windows[key]?.title = title
            } close: { [weak self] in
                self?.close(key)
            }
            .environment(self.manager)
        }
    }

    func finished(_ download: Download) {
        close("progress-\(download.id.uuidString)")
        guard defaults.bool(forKey: Self.showCompleteKey) else { return }
        let key = "complete-\(download.id.uuidString)"
        present(key: key, title: "Download complete", resizable: false, floating: true) {
            DownloadCompleteView(download: download) { [weak self] in self?.close(key) }
        }
    }

    /// Dialogs that need an answer float above other apps: macOS no longer lets a background app
    /// bring itself to the front, so a normal window would open behind the browser.
    private func present(key: String, title: String, resizable: Bool, floating: Bool = false, @ViewBuilder content: () -> some View) {
        let mode = AppearanceMode(rawValue: defaults.string(forKey: AppearanceMode.defaultsKey) ?? "") ?? .system
        let host = NSHostingController(rootView: content().preferredColorScheme(mode.colorScheme))
        host.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.appearance = mode.nsAppearance
        placeOnMainWindowScreen(window)
        if floating {
            // Above every normal window, on whichever desktop is showing, including over full-screen apps.
            window.level = .modalPanel
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        }
        windows[key] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windows[key] = nil
                if let token = self?.resizeObserverTokens.removeValue(forKey: key) {
                    NotificationCenter.default.removeObserver(token)
                }
            }
        }
        // The hosting controller sizes the window to its SwiftUI content
        // after the first placement above, which shifts the window off
        // centre. Re-centre on the target screen whenever the size settles.
        // These pop-ups are not resizable, so this never fights the user.
        let resizeToken = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.placeOnMainWindowScreen(window)
            }
        }
        resizeObserverTokens[key] = resizeToken
        Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, let window, window.isVisible else { return }
            self.placeOnMainWindowScreen(window)
        }
        focus(window)
    }

    /// Center on the screen hosting Holen's visible/key main window (for
    /// example the iPad), else the screen under the mouse, else the main
    /// screen. `window.center()` would always use the primary display.
    private func placeOnMainWindowScreen(_ window: NSWindow) {
        let mainTitles: Set<String> = Trial.enabled ? ["Holen Trial"] : ["Holen", "Holen Trial"]
        let candidates = NSApp.windows.filter { mainTitles.contains($0.title) && $0.isVisible && $0 !== window }
        let reference = candidates.first(where: \.isKeyWindow) ?? candidates.first
        let target = WindowPlacement.targetScreenFrame(
            mainWindowFrame: reference?.frame,
            screenFrames: NSScreen.screens.map(\.visibleFrame),
            mouseLocation: NSEvent.mouseLocation,
            mainScreenFrame: NSScreen.main?.visibleFrame
        )
        if let target {
            let frame = WindowPlacement.centeredFrame(size: window.frame.size, in: target)
            // Skip no-op moves: the didResize observer re-enters here after
            // every setFrame, and an unchanged origin means already centred.
            if frame.origin != window.frame.origin {
                window.setFrame(frame, display: true)
            }
        } else {
            window.center()
        }
    }

    private func focus(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func close(_ key: String) {
        windows.removeValue(forKey: key)?.close()
    }
}

/// What the "Download File Info" dialog edits before the download exists.
@MainActor @Observable
final class DownloadDraft {
    let request: IncomingDownload
    var directory: URL
    var fileName = ""
    var pageTitle: String?
    var note = ""
    var sizeText = ""
    var quality = ""
    var loading = true
    var problem: String?

    init(request: IncomingDownload, directory: URL) {
        self.request = request
        self.directory = directory
    }

    var address: URL {
        switch request {
        case .direct(let url, _, _, _, _, _): url
        case .media(let page, _, _): page
        }
    }

    /// Fills in the name and size: from Holen's cached yt-dlp lookup for videos, from one tiny request for files.
    func load(using manager: DownloadManager) async {
        defer { loading = false }
        switch request {
        case .direct(let url, _, let suggested, let headers, _, _):
            fileName = suggested.flatMap { $0.isEmpty ? nil : MediaCatalog.sanitize($0) } ?? DownloadManager.fileName(from: url)
            if let size = await RemoteFile.size(of: url, headers: headers) {
                sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            }
        case .media(let page, let optionID, let title):
            do {
                let catalog = try await manager.media.catalog(for: page)
                let option = catalog.options.first { $0.id == optionID }
                quality = option?.label ?? ""
                sizeText = option?.detail ?? ""
                fileName = catalog.resolve(optionID: optionID)?.fileName ?? MediaCatalog.sanitize(catalog.info.title)
                if let title, !title.isEmpty {
                    pageTitle = title
                    fileName = MediaCatalog.sanitize(title) + "." + ((fileName as NSString).pathExtension.isEmpty ? "mp4" : (fileName as NSString).pathExtension)
                }
            } catch {
                problem = error.localizedDescription
                fileName = page.host ?? "video"
            }
        }
    }
}
