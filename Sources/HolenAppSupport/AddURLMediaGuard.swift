import Foundation

/// Pure decision for `AddURLSheet`: a video page must never be probed with
/// yt-dlp while Media downloads are OFF (Settings, Media). That probe would
/// otherwise silently download/run the helper the user never enabled.
public enum AddURLMediaGuard {
    public enum Action: Equatable, Sendable {
        /// Ordinary file link: download it directly.
        case directDownload
        /// Video page with Media ON: look up the available qualities.
        case probeQualities
        /// Video page with Media OFF: explain, offer Settings, probe nothing.
        case needsMediaEnabled
    }

    public static func action(isVideoPage: Bool, mediaEnabled: Bool) -> Action {
        guard isVideoPage else { return .directDownload }
        return mediaEnabled ? .probeQualities : .needsMediaEnabled
    }

    public static func shouldProbe(isVideoPage: Bool, mediaEnabled: Bool) -> Bool {
        action(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled) == .probeQualities
    }

    public static func requiresMediaSettings(isVideoPage: Bool, mediaEnabled: Bool) -> Bool {
        action(isVideoPage: isVideoPage, mediaEnabled: mediaEnabled) == .needsMediaEnabled
    }
}
