import CoreServices
import Foundation

public struct WatchBatch: Sendable {
    public let changedPaths: [URL]
    public let requiresFullRescan: Bool

    public init(changedPaths: [URL], requiresFullRescan: Bool) {
        self.changedPaths = changedPaths
        self.requiresFullRescan = requiresFullRescan
    }
}

/// FSEvents watcher scoped strictly to top-level events in watched roots.
/// Events are hints only; callers must inspect disk state through `SafetyGate`.
public final class DirectoryWatcher: @unchecked Sendable {
    public let roots: [URL]
    public let latency: CFTimeInterval

    private let queue = DispatchQueue(label: "com.siddhanth.holen.directory-watcher", qos: .utility)
    private let onBatch: @Sendable (WatchBatch) -> Void
    private var stream: FSEventStreamRef?
    private var canonicalRoots: [String]

    public init(
        roots: [URL],
        latency: CFTimeInterval = 0.25,
        onBatch: @escaping @Sendable (WatchBatch) -> Void
    ) {
        self.roots = roots
        self.latency = latency
        self.onBatch = onBatch
        self.canonicalRoots = roots.map { $0.resolvingSymlinksInPath().path }
    }

    deinit {
        stop()
    }

    public func start() {
        queue.sync {
            guard stream == nil, !roots.isEmpty else { return }
            canonicalRoots = roots.map { $0.resolvingSymlinksInPath().path }
            let paths = canonicalRoots as CFArray

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagUseCFTypes |
                kFSEventStreamCreateFlagNoDefer
            )

            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                Self.callback,
                &context,
                paths,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency,
                flags
            ) else {
                return
            }

            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
            stream = created
        }

        // Initial rescan hint on start so files already present are evaluated per policy.
        onBatch(WatchBatch(changedPaths: [], requiresFullRescan: true))
    }

    public func stop() {
        queue.sync {
            guard let active = stream else { return }
            FSEventStreamStop(active)
            FSEventStreamInvalidate(active)
            FSEventStreamRelease(active)
            stream = nil
        }
    }

    /// Lists direct children of all watched roots directly from disk (no subdirectory traversal).
    public func scanTopLevelEntries(fileManager: FileManager = .default) -> [URL] {
        var results: [URL] = []
        for root in roots {
            guard let children = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                continue
            }
            results.append(contentsOf: children.filter { !TorrentStagingGuard.isTorrentStagingPath($0) })
        }
        return results
    }

    private func handleEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        var directCandidates: [URL] = []
        var seen = Set<String>()
        var rescan = false

        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagRootChanged
        )

        for (index, rawPath) in paths.enumerated() {
            let flag = index < flags.count ? flags[index] : 0
            if (flag & rescanMask) != 0 {
                rescan = true
            }
            let url = URL(fileURLWithPath: rawPath)
            if TorrentStagingGuard.isTorrentStagingPath(url) {
                continue
            }
            let parentPath = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            if canonicalRoots.contains(parentPath) {
                if seen.insert(rawPath).inserted {
                    directCandidates.append(url)
                }
            }
        }

        if !directCandidates.isEmpty || rescan {
            onBatch(WatchBatch(changedPaths: directCandidates, requiresFullRescan: rescan))
        }
    }

    private static let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
        guard let info else { return }
        let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
        let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        let count = Int(numEvents)

        var paths: [String] = []
        paths.reserveCapacity(count)
        var flags: [FSEventStreamEventFlags] = []
        flags.reserveCapacity(count)

        for i in 0..<count {
            if let ptr = CFArrayGetValueAtIndex(cfArray, i) {
                let cfStr = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
                paths.append(cfStr as String)
                flags.append(eventFlags[i])
            }
        }
        watcher.handleEvents(paths: paths, flags: flags)
    }
}
