import AppKit
import HolenCore
import SwiftUI

enum SystemSettingsOpener {
    static func openPrivacySecurity() {
        for url in MediaSecurityPrompt.privacySecuritySettingsURLs {
            if NSWorkspace.shared.open(url) {
                return
            }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}

struct MediaSetupStatusView: View {
    let status: MediaSetupStatus
    let binaryPresent: Bool
    let showRetryInline: Bool
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        switch status {
        case .notSetUp:
            EmptyView()
        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Preparing…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .ready(let version):
            Label(
                version.isEmpty ? "Media helper is ready." : "Media helper is ready (yt-dlp \(version)).",
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout)
            .foregroundStyle(.green)
        case .blockedBySystemSecurity:
            VStack(alignment: .leading, spacing: 8) {
                Label(status.userMessage ?? "", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(MediaSecurityPrompt.instructions(binaryPresent: binaryPresent))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Open Privacy & Security") {
                        SystemSettingsOpener.openPrivacySecurity()
                    }
                    if showRetryInline {
                        Button(MediaSecurityPrompt.retryButtonTitle(binaryPresent: binaryPresent), action: onRetry)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Theme.borderLine(scheme), lineWidth: 1)
            )
        case .failed(let message):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if showRetryInline {
                    Spacer(minLength: 8)
                    Button("Try Again", action: onRetry)
                        .controlSize(.small)
                }
            }
        }
    }
}
