import Foundation

public enum TorrentEngineError: LocalizedError, Equatable, Sendable {
    case validationFailed(TorrentValidationError)
    case taskNotFound(UUID)
    case duplicateInfoHash(String)
    case engineUnavailable(String)
    case invalidStateTransition(from: TorrentState, action: String)

    public var errorDescription: String? {
        switch self {
        case .validationFailed(let error):
            error.localizedDescription
        case .taskNotFound(let id):
            "Torrent task not found: \(id.uuidString)"
        case .duplicateInfoHash(let hash):
            "Torrent is already added (\(hash))"
        case .engineUnavailable(let reason):
            "Torrent engine unavailable: \(reason)"
        case .invalidStateTransition(let from, let action):
            "Cannot \(action) torrent while in state '\(from.rawValue)'"
        }
    }
}

/// Shared staging path conventions for active/incomplete BitTorrent payloads.
/// Payloads write here until 100% piece verification completes, keeping them isolated from `HolenOrganizer`.
public enum TorrentStagingPaths {
    public static let hiddenStagingDirectoryName = ".holen-torrents-staging"
    public static let appSupportStagingDirectoryName = "TorrentsStaging"
    public static let partialMarkerExtension = "torrentpart"

    /// Default per-app staging root under `Application Support/Holen/TorrentsStaging`.
    public static func defaultStagingRoot(applicationSupportDirectory: URL) -> URL {
        applicationSupportDirectory
            .appendingPathComponent("Holen", isDirectory: true)
            .appendingPathComponent(appSupportStagingDirectoryName, isDirectory: true)
    }

    /// Hidden staging directory placed inside a watched folder when co-located staging is required.
    public static func hiddenStagingRoot(in watchedDirectory: URL) -> URL {
        watchedDirectory.appendingPathComponent(hiddenStagingDirectoryName, isDirectory: true)
    }

    /// Per-task staging directory `<stagingRoot>/<taskID>/`.
    public static func taskStagingDirectory(under stagingRoot: URL, taskID: UUID) -> URL {
        stagingRoot.appendingPathComponent(taskID.uuidString, isDirectory: true)
    }
}

/// Zero-dependency core contract for an isolated BitTorrent engine backend (e.g., `libtorrent` helper process).
public protocol TorrentEngine: Sendable {
    func addMagnet(_ magnetURI: String, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask
    func addTorrentFile(_ fileURL: URL, destinationDirectory: URL, startPaused: Bool) async throws -> TorrentTask
    func pause(id: UUID) async throws
    func resume(id: UUID) async throws
    func remove(id: UUID, deleteData: Bool) async throws
    var tasksStream: AsyncStream<[TorrentTask]> { get }
    var isHelperAvailable: Bool { get async }
    var diagnosticsSummary: String { get async }
}

public extension TorrentEngine {
    var isHelperAvailable: Bool { true }
    var diagnosticsSummary: String { "Torrent engine active" }
}
