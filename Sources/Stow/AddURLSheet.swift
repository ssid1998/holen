import AppKit
import MDMCore
import StowAppSupport
import SwiftUI

/// Paste a link. Video pages get a quality picker, anything else downloads directly.
struct AddURLSheet: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(Popups.self) private var popups
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @AppStorage(MediaResolver.enabledKey) private var mediaEnabled = false
    @State private var text = ""
    @State private var phase = Phase.editing

    enum Phase {
        case editing
        case probing
        case choosing(page: URL, title: String, options: [MediaOption], choice: String)
        case failed(String)
    }

    private static let videoHosts = ["youtube.com", "youtu.be", "vimeo.com", "dailymotion.com", "twitch.tv", "x.com",
                                     "twitter.com", "tiktok.com", "instagram.com", "facebook.com", "reddit.com", "bilibili.com"]

    private var url: URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else { return nil }
        return url
    }

    private var isVideoPage: Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return Self.videoHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Enter new address to download").font(.headline)
            TextField("https://", text: $text)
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
                    Text(isVideoPage ? "Holen will look up the available qualities." : "Paste a file link or a video page.")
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
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK", action: next).keyboardShortcut(.defaultAction).disabled(url == nil || isProbing || AddURLMediaGuard.requiresMediaSettings(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled))
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            if let clip = NSPasteboard.general.string(forType: .string), clip.hasPrefix("http") { text = clip }
        }
        .onChange(of: text) { phase = .editing }
    }

    private var isProbing: Bool { if case .probing = phase { true } else { false } }

    private func next() {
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
