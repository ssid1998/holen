import Darwin
import Foundation
import os

public struct SafetyGateConfiguration: Equatable, Sendable {
    public var knownDownloadCooldown: TimeInterval
    public var noEvidenceCooldown: TimeInterval
    public var stabilityInterval: TimeInterval
    public var stabilitySamples: Int

    public init(
        knownDownloadCooldown: TimeInterval = 5.0,
        noEvidenceCooldown: TimeInterval = 120.0,
        stabilityInterval: TimeInterval = 1.5,
        stabilitySamples: Int = 2
    ) {
        self.knownDownloadCooldown = knownDownloadCooldown
        self.noEvidenceCooldown = noEvidenceCooldown
        self.stabilityInterval = stabilityInterval
        self.stabilitySamples = max(1, stabilitySamples)
    }
}

public struct DownloadEvidence: Equatable, Sendable {
    public let hasEvidence: Bool
    public let quarantineAgent: String?
    public let whereFromURLs: [String]
    public let explicitlyReported: Bool

    public init(
        quarantineAgent: String?,
        whereFromURLs: [String],
        explicitlyReported: Bool
    ) {
        self.quarantineAgent = quarantineAgent
        self.whereFromURLs = whereFromURLs
        self.explicitlyReported = explicitlyReported
        self.hasEvidence = explicitlyReported || quarantineAgent != nil || !whereFromURLs.isEmpty
    }
}

public enum WaitReason: Equatable, Sendable {
    case partialExtension
    case partialSibling
    case engineInFlight
    case openFileHandle(pids: [pid_t])
    case fileLocked
    case unstableSizeOrTime
    case coolingDown(remaining: TimeInterval, hasEvidence: Bool)
    case held(until: Date)
}

public enum SafetyDecision: Equatable, Sendable {
    case ready(fingerprint: FileFingerprint, evidence: DownloadEvidence)
    case wait(WaitReason)
    case skip(SkipReason)
    case restoredExcluded
}

/// Implements G1–G8 finish-wait safety checks before any file may be queued or moved.
public actor SafetyGate {
    public let configuration: SafetyGateConfiguration

    private var inFlightEnginePaths: Set<String> = []
    private var torrentStagingRoots: Set<String> = []
    private var holds: [String: Date] = [:]
    private var restoredExcludedPaths: Set<String> = []
    private var restoredExcludedInodes: Set<FileIdentity> = []
    private var reportedEvidencePaths: Set<String> = []
    private var stabilityHistory: [String: StabilityRecord] = [:]

    private struct FileIdentity: Hashable {
        let volumeID: UInt64
        let inode: UInt64
    }

    private struct StabilityRecord {
        var fingerprint: FileFingerprint
        var consecutiveMatches: Int
        var lastSampleTime: Date
    }

    public init(configuration: SafetyGateConfiguration = SafetyGateConfiguration()) {
        self.configuration = configuration
    }

    // MARK: - External State Registration (G3, G7 evidence, G8)

    public func registerInFlight(url: URL) {
        inFlightEnginePaths.insert(canonicalPath(url))
    }

    public func unregisterInFlight(url: URL) {
        inFlightEnginePaths.remove(canonicalPath(url))
    }

    public func registerTorrentStagingDirectory(_ url: URL) {
        torrentStagingRoots.insert(url.resolvingSymlinksInPath().path)
    }

    public func unregisterTorrentStagingDirectory(_ url: URL) {
        torrentStagingRoots.remove(url.resolvingSymlinksInPath().path)
    }

    public func isInTorrentStagingDirectory(_ url: URL) -> Bool {
        TorrentStagingGuard.isTorrentStagingPath(url, additionalStagingRoots: torrentStagingRoots)
    }

    public func markDownloadEvidence(for url: URL) {
        reportedEvidencePaths.insert(canonicalPath(url))
    }

    public func hold(url: URL, duration: TimeInterval, now: Date = Date()) {
        holds[canonicalPath(url)] = now.addingTimeInterval(duration)
    }

    public func releaseHold(for url: URL) {
        holds.removeValue(forKey: canonicalPath(url))
    }

    public func markRestoredExcluded(url: URL, fingerprint: FileFingerprint? = nil) {
        restoredExcludedPaths.insert(canonicalPath(url))
        if let fingerprint {
            restoredExcludedInodes.insert(FileIdentity(volumeID: fingerprint.volumeID, inode: fingerprint.inode))
        }
    }

    public func clearRestoredExclusion(for url: URL, fingerprint: FileFingerprint? = nil) {
        restoredExcludedPaths.remove(canonicalPath(url))
        if let fingerprint {
            restoredExcludedInodes.remove(FileIdentity(volumeID: fingerprint.volumeID, inode: fingerprint.inode))
        }
    }

    public func resetStability(for url: URL) {
        stabilityHistory.removeValue(forKey: canonicalPath(url))
    }

    // MARK: - Gate Evaluation (G1–G8)

    /// Evaluates G1–G8 across `configuration.stabilitySamples` separated by `configuration.stabilityInterval`.
    public func evaluateWithStabilityWait(url: URL, in watchedRoot: URL) async -> SafetyDecision {
        for sampleIndex in 0..<configuration.stabilitySamples {
            let decision = evaluateOnce(url: url, in: watchedRoot, now: Date())
            switch decision {
            case .ready:
                return decision
            case .wait(.unstableSizeOrTime) where sampleIndex + 1 < configuration.stabilitySamples:
                let nanos = UInt64(max(0, configuration.stabilityInterval) * 1_000_000_000)
                if nanos > 0 {
                    try? await Task.sleep(nanoseconds: nanos)
                }
            default:
                return decision
            }
        }
        return evaluateOnce(url: url, in: watchedRoot, now: Date())
    }

    /// Single-pass G1–G8 check (advances the G6 stability tracker when `now` advances by `stabilityInterval`).
    ///
    /// `openSnapshot` (from `validatedOpenSnapshot()`) batches the G4 check for
    /// bulk passes: one system-wide enumeration of open-file identities instead
    /// of a per-file `proc_listpidspath` kernel scan (~0.17s per file on a busy
    /// Mac — 335 files froze onboarding preview at 0% for minutes, 18 Dec).
    /// Pass `nil` (default) for the exact per-file check.
    public func evaluateOnce(url: URL, in watchedRoot: URL, now: Date = Date(), openSnapshot: Set<String>? = nil) -> SafetyDecision {
        let key = canonicalPath(url)

        if TorrentStagingGuard.isTorrentStagingPath(url, additionalStagingRoots: torrentStagingRoots) {
            stabilityHistory.removeValue(forKey: key)
            return .skip(.torrentStaging)
        }

        // Scope invariants first (top-level regular non-zero unlocked file only).
        let scope = ScopeFilter.inspectCandidate(url, in: watchedRoot)
        let fingerprint: FileFingerprint
        let isPartialName: Bool
        switch scope {
        case .failure(let skipReason):
            // G1: report partial extension as wait if it's a directory bundle like `.download`.
            if skipReason == .directoryOrBundle, ScopeFilter.isPartialExtension(url.lastPathComponent) {
                return .wait(.partialExtension)
            }
            stabilityHistory.removeValue(forKey: key)
            return .skip(skipReason)
        case .success(let result):
            fingerprint = result.fingerprint
            isPartialName = result.isPartialName
        }

        // G1: Partial download extensions never move.
        if isPartialName {
            return .wait(.partialExtension)
        }

        // G2: Partial sibling file exists (e.g. `x.zip` while `x.zip.part` exists).
        if ScopeFilter.hasPartialSibling(for: url) {
            return .wait(.partialSibling)
        }

        // G8: Restored-file auto-sort exclusion & active CLI/API holds.
        if restoredExcludedPaths.contains(key) ||
            restoredExcludedInodes.contains(FileIdentity(volumeID: fingerprint.volumeID, inode: fingerprint.inode)) {
            return .restoredExcluded
        }
        if let holdUntil = holds[key] {
            if holdUntil > now {
                return .wait(.held(until: holdUntil))
            } else {
                holds.removeValue(forKey: key)
            }
        }

        // G3: Registered in-flight by download engine.
        if inFlightEnginePaths.contains(key) {
            return .wait(.engineInFlight)
        }

        // G4: Native libproc check for any process holding an open FD on the file.
        if let openSnapshot {
            if openSnapshot.contains(Self.identityKey(volumeID: fingerprint.volumeID, inode: fingerprint.inode)) {
                stabilityHistory.removeValue(forKey: key)
                return .wait(.openFileHandle(pids: []))
            }
        } else if let openPIDs = Self.openProcessIDs(forPath: url.path) {
            if !openPIDs.isEmpty {
                stabilityHistory.removeValue(forKey: key)
                return .wait(.openFileHandle(pids: openPIDs))
            }
        } else {
            // Fail closed if proc_listpidspath errors.
            return .wait(.openFileHandle(pids: []))
        }

        // G5: Non-blocking flock + fcntl(F_GETLK) lock probe.
        if Self.isFileLocked(atPath: url.path) {
            stabilityHistory.removeValue(forKey: key)
            return .wait(.fileLocked)
        }

        // G6: Size and mtime stability across `stabilitySamples` separated by `stabilityInterval`.
        if configuration.stabilitySamples > 1 {
            if var existing = stabilityHistory[key], existing.fingerprint == fingerprint {
                if now.timeIntervalSince(existing.lastSampleTime) >= configuration.stabilityInterval {
                    existing.consecutiveMatches += 1
                    existing.lastSampleTime = now
                    stabilityHistory[key] = existing
                }
                if existing.consecutiveMatches < configuration.stabilitySamples {
                    return .wait(.unstableSizeOrTime)
                }
            } else {
                stabilityHistory[key] = StabilityRecord(
                    fingerprint: fingerprint,
                    consecutiveMatches: 1,
                    lastSampleTime: now
                )
                return .wait(.unstableSizeOrTime)
            }
        }

        // G7: Cooldown window (5 s with download evidence, 120 s without evidence).
        let evidence = DownloadEvidence(
            quarantineAgent: ExtendedAttributes.quarantineAgentName(at: url),
            whereFromURLs: ExtendedAttributes.whereFromURLs(at: url),
            explicitlyReported: reportedEvidencePaths.contains(key)
        )
        let requiredCooldown = evidence.hasEvidence
            ? configuration.knownDownloadCooldown
            : configuration.noEvidenceCooldown
        let elapsedSinceMod = now.timeIntervalSince(fingerprint.modificationDate)
        if elapsedSinceMod < requiredCooldown {
            let remaining = requiredCooldown - elapsedSinceMod
            return .wait(.coolingDown(remaining: remaining, hasEvidence: evidence.hasEvidence))
        }

        return .ready(fingerprint: fingerprint, evidence: evidence)
    }

    // MARK: - Low-level Probes (G4, G5)

    /// Returns PIDs currently holding an open file descriptor to `path`, or `nil` on unexpected failure.
    public static func openProcessIDs(forPath path: String) -> [pid_t]? {
        var capacity = 64
        while capacity <= 4096 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.stride)
            let result = path.withCString { cPath in
                proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, cPath, 0, &pids, bufferBytes)
            }
            if result < 0 {
                return nil
            }
            if result == 0 {
                return []
            }
            let count = Int(result) / MemoryLayout<pid_t>.stride
            if count < capacity {
                return Array(pids.prefix(count))
            }
            capacity *= 2
        }
        return nil
    }

    static func identityKey(volumeID: UInt64, inode: UInt64) -> String {
        "\(volumeID):\(inode)"
    }

    /// One-pass enumeration of every file identity (`st_dev:st_ino`) currently
    /// held open by any process, via libproc fd listing + vnode info. Returns
    /// an empty set if enumeration is unavailable. Callers that rely on this
    /// for the G4 gate must use `validatedOpenSnapshot()` instead, which
    /// refuses to vouch for a redacted/empty enumeration.
    public static func openFileIdentitiesSnapshot() -> Set<String> {
        var keys = Set<String>()
        let pidBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard pidBytes > 0 else { return keys }
        var pidBuffer = [pid_t](repeating: 0, count: Int(pidBytes) / MemoryLayout<pid_t>.stride)
        let written = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pidBuffer, Int32(pidBytes))
        guard written > 0 else { return keys }
        for pid in pidBuffer.prefix(Int(written) / MemoryLayout<pid_t>.stride) where pid > 0 {
            let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytes > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(fdBytes) / MemoryLayout<proc_fdinfo>.stride)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fdBytes))
            guard got > 0 else { continue }
            for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfo()
                // NOTE: fd flavors belong to proc_pidfdinfo, not proc_pidinfo
                // (flavor 1 there is PROC_PIDLISTFDS again — wrong-API calls
                // silently return redacted/empty vnode info).
                let r = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &info, Int32(MemoryLayout<vnode_fdinfo>.size))
                if r > 0 && info.pvi.vi_stat.vst_ino > 0 {
                    keys.insert(identityKey(volumeID: UInt64(info.pvi.vi_stat.vst_dev), inode: info.pvi.vi_stat.vst_ino))
                }
            }
        }
        return keys
    }

    private static let snapshotLog = Logger(subsystem: "com.siddhanth.holen", category: "sort")

    /// `openFileIdentitiesSnapshot()` that proves itself before being trusted:
    /// the enumeration must contain a probe file this process holds open
    /// itself (or, failing that, this process's own executable identity,
    /// always held open by the kernel) plus a sane number of entries. The
    /// probe file matters: checking only the executable's on-disk identity
    /// fails when the app bundle was replaced while an older copy kept
    /// running — the kernel then holds the old inode, not the path's — and
    /// validation wrongly fell back to the slow per-file scan (observed
    /// live: a 333-file preview taking 64s). If the platform redacts vnode
    /// info for this process (observed in restricted/sandboxed contexts),
    /// returns `nil` so callers fall back to the exact per-file
    /// `proc_listpidspath` check.
    public static func validatedOpenSnapshot() -> Set<String>? {
        let snapshot = openFileIdentitiesSnapshot()
        var probeFound = false
        let probeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("holen-snapshot-probe-\(UUID().uuidString)")
        if FileManager.default.createFile(atPath: probeURL.path, contents: Data([0])) {
            defer { try? FileManager.default.removeItem(at: probeURL) }
            let fd = open(probeURL.path, O_RDONLY)
            if fd >= 0 {
                defer { close(fd) }
                var info = stat()
                if fstat(fd, &info) == 0 {
                    probeFound = snapshot.contains(identityKey(volumeID: UInt64(info.st_dev), inode: UInt64(info.st_ino)))
                }
            }
        }
        let executableFound: Bool = {
            guard let executable = CommandLine.arguments.first,
                  let fingerprint = try? FileFingerprint.inspect(URL(fileURLWithPath: executable)).fingerprint
            else { return false }
            return snapshot.contains(identityKey(volumeID: fingerprint.volumeID, inode: fingerprint.inode))
        }()
        guard snapshot.count > 50, probeFound || executableFound else {
            snapshotLog.notice("open-file snapshot fallback entries=\(snapshot.count) probeFound=\(probeFound) executableFound=\(executableFound)")
            return nil
        }
        return snapshot
    }

    /// Probes both BSD `flock` and POSIX `fcntl(F_GETLK)` non-blockingly. Returns `true` if locked or unreadable.
    public static func isFileLocked(atPath path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if fd < 0 {
            // If another process holds an exclusive O_EXLOCK or file is inaccessible, fail closed.
            return errno == EWOULDBLOCK || errno == EAGAIN || errno == EACCES || errno == EPERM
        }
        defer { close(fd) }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            return true
        }
        _ = flock(fd, LOCK_UN)

        var lock = Darwin.flock(
            l_start: 0,
            l_len: 0,
            l_pid: 0,
            l_type: Int16(F_WRLCK),
            l_whence: Int16(SEEK_SET)
        )
        if fcntl(fd, F_GETLK, &lock) != 0 {
            return true
        }
        return lock.l_type != Int16(F_UNLCK)
    }

    private func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}
