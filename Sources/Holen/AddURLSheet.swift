import AppKit
import HolenCore
import HolenAppSupport
import HolenOrganizer
import SwiftUI
import UniformTypeIdentifiers

/// Paste a link (HTTP/HTTPS or magnet:) or choose a .torrent file. Video pages get a quality picker.
struct AddURLSheet: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(TorrentManager.self) private var torrentManager
    @Environment(Popups.self) private var popups
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @AppStorage(MediaResolver.enabledKey) private var mediaEnabled = false
    @State private var text = ""
    @State private var phase = Phase.editing
    var onTorrentAdded: (() -> Void)? = nil

    enum Phase {
        case editing
        case probing
        case choosing(page: URL, title: String, options: [MediaOption], choice: String)
        case failed(String)
    }

    private static let videoHosts = ["youtube.com", "youtu.be", "vimeo.com", "dailymotion.com", "twitch.tv", "x.com",
                                     "twitter.com", "tiktok.com", "instagram.com", "facebook.com", "reddit.com", "bilibili.com"]

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isMagnetLink: Bool {
        trimmedText.lowercased().hasPrefix("magnet:")
    }

    private var url: URL? {
        guard let url = URL(string: trimmedText), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else { return nil }
        return url
    }

    private var canSubmit: Bool {
        (url != nil || isMagnetLink) && !isProbing
    }

    private var isVideoPage: Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return Self.videoHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Enter new address to download").font(.headline)
            TextField("https:// or magnet:?xt=urn:btih:…", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(next)
            switch phase {
            case .editing:
                if AddURLMediaGuard.requiresMediaSettings(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Video downloads are turned off. Enable them in Settings \u{2192} Media to download from video pages.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Open Settings\u{2026}") {
                            NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
                            openSettings()
                        }
                    }
                } else {
                    Text(helperHint)
                        .font(.callout).foregroundStyle(.secondary)
                }
            case .probing:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Finding qualities…") }
                    .font(.callout).foregroundStyle(.secondary)
            case .choosing(let page, let title, let options, let choice):
                Text(title).font(.callout.bold()).lineLimit(2)
                Picker("Quality", selection: Binding(
                    get: { choice },
                    set: { phase = .choosing(page: page, title: title, options: options, choice: $0) }
                )) {
                    ForEach(options, id: \.id) { option in
                        Text(option.detail.isEmpty ? option.label : "\(option.label)  ·  \(option.detail)").tag(option.id)
                    }
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
            }
            HStack {
                Button("Choose .torrent…", action: chooseTorrentFile)
                    .disabled(isProbing)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK", action: next).keyboardShortcut(.defaultAction).disabled(!canSubmit || AddURLMediaGuard.requiresMediaSettings(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled))
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            if let clip = NSPasteboard.general.string(forType: .string) {
                let candidate = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix("http") || candidate.lowercased().hasPrefix("magnet:") {
                    text = candidate
                }
            }
        }
        .onChange(of: text) { phase = .editing }
    }

    private var helperHint: String {
        if isMagnetLink {
            return "Magnet link detected. Holen will validate and stage this torrent safely until verified."
        }
        return isVideoPage
            ? "Holen will look up the available qualities."
            : "Paste a file link, video page, magnet: link, or choose a .torrent file."
    }

    private var isProbing: Bool { if case .probing = phase { true } else { false } }

    private func chooseTorrentFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose a .torrent file"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        phase = .probing
        Task {
            do {
                _ = try await torrentManager.addTorrentFile(fileURL)
                onTorrentAdded?()
                dismiss()
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func next() {
        if isMagnetLink {
            phase = .probing
            let raw = trimmedText
            Task {
                do {
                    _ = try await torrentManager.addMagnet(raw)
                    onTorrentAdded?()
                    dismiss()
                } catch {
                    phase = .failed(error.localizedDescription)
                }
            }
            return
        }
        guard let url else { return }
        if case .choosing(let page, _, _, let choice) = phase {
            dismiss()
            return popups.confirm(.media(page: page, optionID: choice, title: nil))
        }
        // Media-OFF guard: never probe a video page (catalog/resolveExecutable
        // would download and run yt-dlp) while Media is disabled. The editing
        // phase already shows the explanation and Settings button.
        switch AddURLMediaGuard.action(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled) {
        case .needsMediaEnabled:
            phase = .editing
            return
        case .directDownload:
            dismiss()
            return popups.confirm(.direct(url: url, referrer: nil, fileName: nil, headers: [:]))
        case .probeQualities:
            break
        }
        phase = .probing
        Task {
            do {
                let catalog = try await manager.media.catalog(for: url)
                let options = catalog.options
                guard let first = options.first else { return phase = .failed("No downloadable streams found") }
                phase = .choosing(page: url, title: catalog.info.title, options: options, choice: first.id)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
