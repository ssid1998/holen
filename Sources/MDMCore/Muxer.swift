import AVFoundation
import Foundation

/// Combines a video-only and an audio-only stream into one file without re-encoding.
enum Muxer {
    static func merge(video: URL, audio: URL, into output: URL, ffmpeg: URL? = MediaResolver.ffmpeg) async throws {
        try? FileManager.default.removeItem(at: output)
        if let ffmpeg {
            let result = try await MediaResolver.run(ffmpeg, [
                "-nostdin", "-loglevel", "error", "-y", "-i", video.path, "-i", audio.path,
                "-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-movflags", "+faststart", output.path,
            ])
            guard result.status == 0 else { throw MediaError.extractionFailed("Merge failed: \(result.stderr)") }
            return
        }
        // Without ffmpeg, AVFoundation can pass through H.264 + AAC, which is what the catalog offers then.
        let composition = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (audio, .audio)] {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let target = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw MediaError.extractionFailed("Merge failed: missing \(type.rawValue) track") }
            let range = try await track.load(.timeRange)
            try target.insertTimeRange(range, of: track, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaError.extractionFailed("Merge failed: export unavailable")
        }
        if #available(macOS 15, *) {
            try await export.export(to: output, as: .mp4)
        } else {
            export.outputURL = output
            export.outputFileType = .mp4
            await export.export()
            if let error = export.error { throw error }
        }
    }
}
