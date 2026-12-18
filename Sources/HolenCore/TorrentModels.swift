import Foundation

/// Lifecycle state for a BitTorrent transfer managed by a `TorrentEngine`.
public enum TorrentState: String, Codable, Equatable, Hashable, Sendable {
    case queued
    case fetchingMetadata
    case downloading
    case verifying
    case seeding
    case paused
    case completed
    case failed

    public var isActive: Bool {
        switch self {
        case .fetchingMetadata, .downloading, .verifying, .seeding:
            true
        case .queued, .paused, .completed, .failed:
            false
        }
    }

    public var canPause: Bool {
        switch self {
        case .queued, .fetchingMetadata, .downloading, .verifying, .seeding:
            true
        case .paused, .completed, .failed:
            false
        }
    }

    public var canResume: Bool {
        switch self {
        case .paused, .failed:
            true
        case .queued, .fetchingMetadata, .downloading, .verifying, .seeding, .completed:
            false
        }
    }

    /// True only once the torrent has finished downloading and passed 100% piece verification.
    public var hasCompletedPayload: Bool {
        self == .completed || self == .seeding
    }
}

/// One contiguous piece-range bin mapped for the 8-segment bottom inspector.
public struct TorrentInspectorSegment: Codable, Equatable, Sendable {
    public let index: Int
    public let pieceRange: Range<Int>
    public let verifiedCount: Int
    public let totalCount: Int

    public init(index: Int, pieceRange: Range<Int>, verifiedCount: Int, totalCount: Int) {
        self.index = index
        self.pieceRange = pieceRange
        self.verifiedCount = max(0, min(verifiedCount, max(0, totalCount)))
        self.totalCount = max(0, totalCount)
    }

    /// Fill ratio in `0.0...1.0` for this inspector bin.
    public var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(1.0, max(0.0, Double(verifiedCount) / Double(totalCount)))
    }
}

/// Piece-level verification progress for a torrent, with deterministic mapping into 8 inspector segments.
public struct TorrentPieceProgress: Codable, Equatable, Sendable {
    public let totalPieces: Int
    public let verifiedPieces: Int
    public let pieceLength: Int64?
    /// Optional per-piece verification bitfield (`count == totalPieces`).
    /// When omitted, `verifiedPieces` is treated as a contiguous prefix `0..<verifiedPieces`.
    public let verifiedBitfield: [Bool]?

    public init(
        totalPieces: Int,
        verifiedPieces: Int,
        pieceLength: Int64? = nil,
        verifiedBitfield: [Bool]? = nil
    ) {
        let clampedTotal = max(0, totalPieces)
        self.totalPieces = clampedTotal
        self.pieceLength = pieceLength.flatMap { $0 > 0 ? $0 : nil }

        if let bitfield = verifiedBitfield, bitfield.count == clampedTotal {
            self.verifiedBitfield = bitfield
            self.verifiedPieces = bitfield.reduce(0) { $0 + ($1 ? 1 : 0) }
        } else {
            self.verifiedBitfield = nil
            self.verifiedPieces = max(0, min(verifiedPieces, clampedTotal))
        }
    }

    public static let empty = TorrentPieceProgress(totalPieces: 0, verifiedPieces: 0)

    public var overallFraction: Double {
        guard totalPieces > 0 else { return 0 }
        return min(1.0, max(0.0, Double(verifiedPieces) / Double(totalPieces)))
    }

    public var isComplete: Bool {
        totalPieces > 0 && verifiedPieces >= totalPieces
    }

    /// Maps `0..<totalPieces` into `count` contiguous piece-range bins (default 8) for the inspector bar.
    public func inspectorSegments(count: Int = 8) -> [TorrentInspectorSegment] {
        let binCount = max(1, count)
        guard totalPieces > 0 else {
            return (0..<binCount).map {
                TorrentInspectorSegment(index: $0, pieceRange: 0..<0, verifiedCount: 0, totalCount: 0)
            }
        }

        if totalPieces < binCount {
            return (0..<binCount).map { bin in
                let pieceIndex = (bin * totalPieces) / binCount
                let verified = isPieceVerified(at: pieceIndex) ? 1 : 0
                return TorrentInspectorSegment(
                    index: bin,
                    pieceRange: pieceIndex..<(pieceIndex + 1),
                    verifiedCount: verified,
                    totalCount: 1
                )
            }
        }

        return (0..<binCount).map { bin in
            let start = (bin * totalPieces) / binCount
            let end = ((bin + 1) * totalPieces) / binCount
            let range = start..<end
            let verified: Int
            if let bitfield = verifiedBitfield {
                var countInBin = 0
                for idx in range where bitfield[idx] {
                    countInBin += 1
                }
                verified = countInBin
            } else {
                verified = max(0, min(verifiedPieces, end) - start)
            }
            return TorrentInspectorSegment(
                index: bin,
                pieceRange: range,
                verifiedCount: verified,
                totalCount: range.count
            )
        }
    }

    /// Convenience fill ratios (`0.0...1.0`) for each of the `count` inspector bins.
    public func segmentFillFractions(count: Int = 8) -> [Double] {
        inspectorSegments(count: count).map(\.fraction)
    }

    /// Projects torrent piece progress into `HolenCore.Segment` byte ranges so existing inspector bars can render it.
    public func projectedHolenSegments(totalBytes: Int64, count: Int = 8) -> [Segment] {
        guard totalBytes > 0 else { return [] }
        let bins = inspectorSegments(count: count)
        let binCount = Int64(bins.count)
        return bins.enumerated().compactMap { offset, bin in
            let idx = Int64(offset)
            let start = (idx * totalBytes) / binCount
            let endExclusive = ((idx + 1) * totalBytes) / binCount
            guard endExclusive > start else { return nil }
            let span = endExclusive - start
            let received = Int64((Double(span) * bin.fraction).rounded())
            return Segment(
                start: start,
                end: endExclusive - 1,
                received: max(0, min(span, received))
            )
        }
    }

    private func isPieceVerified(at index: Int) -> Bool {
        guard index >= 0 && index < totalPieces else { return false }
        if let bitfield = verifiedBitfield {
            return bitfield[index]
        }
        return index < verifiedPieces
    }
}

/// Named failure categories surfaced in the Torrents list and inspector (`UI_UX_SPEC.md` §4).
public enum TorrentFailureReason: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case checkingFailed
    case stalledNoPeers
    case diskFull
    case handoffFailed

    public var displayText: String {
        switch self {
        case .checkingFailed: "Checking failed"
        case .stalledNoPeers: "Stalled · no peers"
        case .diskFull: "Disk full"
        case .handoffFailed: "Handoff failed"
        }
    }

    /// Maps raw engine/OS error strings to a known user-facing failure category.
    public static func infer(from message: String?) -> TorrentFailureReason {
        let lower = (message ?? "").lowercased()
        if lower.contains("disk full") || lower.contains("no space") || lower.contains("enospc") || lower.contains("disk") || lower.contains("space") {
            return .diskFull
        }
        if lower.contains("handoff") || lower.contains("rename") || lower.contains("destination") || lower.contains("move") {
            return .handoffFailed
        }
        if lower.contains("stalled") || lower.contains("no peers") || lower.contains("peer") || lower.contains("seed") || lower.contains("tracker") || lower.contains("timeout") {
            return .stalledNoPeers
        }
        return .checkingFailed
    }
}

/// Origin of a torrent task.
public enum TorrentSource: Codable, Equatable, Hashable, Sendable {
    case magnet(String)
    case torrentFile(URL)
}

/// Snapshot of a single BitTorrent task surfaced by a `TorrentEngine`.
public struct TorrentTask: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var infoHash: String?
    public var name: String
    public var source: TorrentSource
    public var state: TorrentState
    public var pieceProgress: TorrentPieceProgress
    public var totalBytes: Int64?
    public var downloadedBytes: Int64
    public var uploadedBytes: Int64
    public var downloadBytesPerSecond: Int64
    public var uploadBytesPerSecond: Int64
    public var connectedPeers: Int
    public var connectedSeeds: Int
    public var stagingDirectory: URL
    public var destinationDirectory: URL
    public var addedAt: Date
    public var completedAt: Date?
    public var failureReason: TorrentFailureReason?
    public var errorMessage: String?

    public init(
        id: UUID = UUID(),
        infoHash: String? = nil,
        name: String,
        source: TorrentSource,
        state: TorrentState = .queued,
        pieceProgress: TorrentPieceProgress = .empty,
        totalBytes: Int64? = nil,
        downloadedBytes: Int64 = 0,
        uploadedBytes: Int64 = 0,
        downloadBytesPerSecond: Int64 = 0,
        uploadBytesPerSecond: Int64 = 0,
        connectedPeers: Int = 0,
        connectedSeeds: Int = 0,
        stagingDirectory: URL,
        destinationDirectory: URL,
        addedAt: Date = Date(),
        completedAt: Date? = nil,
        failureReason: TorrentFailureReason? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.infoHash = infoHash
        self.name = name
        self.source = source
        self.state = state
        self.pieceProgress = pieceProgress
        self.totalBytes = totalBytes
        self.downloadedBytes = max(0, downloadedBytes)
        self.uploadedBytes = max(0, uploadedBytes)
        self.downloadBytesPerSecond = max(0, downloadBytesPerSecond)
        self.uploadBytesPerSecond = max(0, uploadBytesPerSecond)
        self.connectedPeers = max(0, connectedPeers)
        self.connectedSeeds = max(0, connectedSeeds)
        self.stagingDirectory = stagingDirectory
        self.destinationDirectory = destinationDirectory
        self.addedAt = addedAt
        self.completedAt = completedAt
        self.failureReason = failureReason
        self.errorMessage = errorMessage
    }

    public var resolvedFailureReason: TorrentFailureReason? {
        guard state == .failed else { return nil }
        return failureReason ?? TorrentFailureReason.infer(from: errorMessage)
    }

    /// True only when the task has completed 100% piece verification and is safe to hand off to `HolenOrganizer`.
    public var isReadyForHandoff: Bool {
        state.hasCompletedPayload && pieceProgress.isComplete
    }
}
