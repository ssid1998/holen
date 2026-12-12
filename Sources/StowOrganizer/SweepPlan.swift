import Foundation

public struct SweepPlanItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let destinationDirectory: URL
    public let proposedDestinationURL: URL
    public let destinationFolderName: String
    public let reason: String
    public let fingerprint: FileFingerprint
    public let sourceApp: String?
    public let tag: String?
    let previewFolderIdentity: ExclusiveMover.FolderIdentity?
    public let requiresFolderApproval: Bool
    public var isIncluded: Bool

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        destinationDirectory: URL,
        destinationFolderName: String,
        reason: String,
        fingerprint: FileFingerprint,
        sourceApp: String? = nil,
        tag: String? = nil,
        requiresFolderApproval: Bool = false,
        isIncluded: Bool = true
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.destinationDirectory = destinationDirectory
        self.proposedDestinationURL = destinationDirectory.appendingPathComponent(sourceURL.lastPathComponent)
        self.destinationFolderName = destinationFolderName
        self.reason = reason
        self.fingerprint = fingerprint
        self.sourceApp = sourceApp
        self.tag = tag
        self.previewFolderIdentity = ExclusiveMover.folderIdentity(destinationDirectory)
        self.requiresFolderApproval = requiresFolderApproval
        self.isIncluded = isIncluded
    }
}

public struct SkippedPlanItem: Equatable, Sendable {
    public let sourceURL: URL
    public let reason: String

    public init(sourceURL: URL, reason: String) {
        self.sourceURL = sourceURL
        self.reason = reason
    }
}

public struct SweepPlan: Equatable, Sendable {
    public let id: UUID
    public let rootURL: URL
    public let createdAt: Date
    public var items: [SweepPlanItem]
    public let skipped: [SkippedPlanItem]
    public let unapprovedExistingFolders: [URL]

    public init(
        id: UUID = UUID(),
        rootURL: URL,
        createdAt: Date = Date(),
        items: [SweepPlanItem],
        skipped: [SkippedPlanItem] = [],
        unapprovedExistingFolders: [URL] = []
    ) {
        self.id = id
        self.rootURL = rootURL
        self.createdAt = createdAt
        self.items = items
        self.skipped = skipped
        self.unapprovedExistingFolders = unapprovedExistingFolders
    }

    public var includedItems: [SweepPlanItem] {
        items.filter(\.isIncluded)
    }

    public mutating func setIncluded(_ included: Bool, for id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isIncluded = included
    }

    public mutating func exclude(ids: Set<UUID>) {
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].isIncluded = false
        }
    }

    public func excluding(ids: Set<UUID>) -> SweepPlan {
        var copy = self
        copy.exclude(ids: ids)
        return copy
    }
}

public struct SweepFailure: Equatable, Sendable {
    public let item: SweepPlanItem
    public let errorDescription: String
    public let recoveryRequired: Bool

    public init(item: SweepPlanItem, errorDescription: String, recoveryRequired: Bool = false) {
        self.item = item
        self.errorDescription = errorDescription
        self.recoveryRequired = recoveryRequired
    }
}

public struct SweepApplyResult: Equatable, Sendable {
    public let batchID: UUID
    public let moved: [MoveResult]
    public let skippedExcluded: [SweepPlanItem]
    public let skippedGateOrChanged: [SkippedPlanItem]
    public let skippedAwaitingFolderApproval: [SweepPlanItem]
    public let failures: [SweepFailure]

    public init(
        batchID: UUID,
        moved: [MoveResult],
        skippedExcluded: [SweepPlanItem],
        skippedGateOrChanged: [SkippedPlanItem],
        skippedAwaitingFolderApproval: [SweepPlanItem],
        failures: [SweepFailure]
    ) {
        self.batchID = batchID
        self.moved = moved
        self.skippedExcluded = skippedExcluded
        self.skippedGateOrChanged = skippedGateOrChanged
        self.skippedAwaitingFolderApproval = skippedAwaitingFolderApproval
        self.failures = failures
    }
}

/// Persisted D4 state: existing baseline files are never auto-sorted, and new arrivals
/// only auto-sort after the user's first approved Preview Sweep.
public struct AutoSortPolicyState: Codable, Equatable, Sendable {
    public var hasCompletedFirstPreviewSweep: Bool
    public var baselinePaths: Set<String>
    public var approvedRootPath: String?
    public var approvedRootPaths: Set<String>

    public init(
        hasCompletedFirstPreviewSweep: Bool = false,
        baselinePaths: Set<String> = [],
        approvedRootPath: String? = nil,
        approvedRootPaths: Set<String> = []
    ) {
        self.hasCompletedFirstPreviewSweep = hasCompletedFirstPreviewSweep
        self.baselinePaths = baselinePaths
        self.approvedRootPath = approvedRootPath
        self.approvedRootPaths = approvedRootPaths
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasCompletedFirstPreviewSweep = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedFirstPreviewSweep) ?? false
        baselinePaths = try container.decodeIfPresent(Set<String>.self, forKey: .baselinePaths) ?? []
        approvedRootPath = try container.decodeIfPresent(String.self, forKey: .approvedRootPath)
        approvedRootPaths = try container.decodeIfPresent(Set<String>.self, forKey: .approvedRootPaths) ?? []
    }

    public func isRootApproved(_ canonicalRootPath: String) -> Bool {
        approvedRootPath == canonicalRootPath || approvedRootPaths.contains(canonicalRootPath)
    }
}

/// Pure preview-vs-apply organizer planner (FS-06, AD-11, D4).
/// `preview(...)` performs zero disk writes and creates zero folders.
/// `apply(...)` re-runs `SafetyGate`, enforces existing-folder approval, moves via `ExclusiveMover`,
/// and records everything in `UndoJournal`.
public actor SweepPlanner {
    public let safetyGate: SafetyGate
    public let mover: ExclusiveMover
    public let metadataStore: SourceMetadataStore
    public var configuration: Layer1Configuration
    public let policyStateURL: URL?

    private var policyState: AutoSortPolicyState
    private var onMovedCallback: (@Sendable (MoveResult) async -> Void)?
    private var layer2: Layer2Classifier?
    private var layer2Revision = 0

    public init(
        safetyGate: SafetyGate,
        mover: ExclusiveMover,
        metadataStore: SourceMetadataStore,
        configuration: Layer1Configuration = .default,
        policyStateURL: URL? = nil,
        onMoved: (@Sendable (MoveResult) async -> Void)? = nil
    ) {
        self.safetyGate = safetyGate
        self.mover = mover
        self.metadataStore = metadataStore
        self.configuration = configuration
        self.policyStateURL = policyStateURL
        self.policyState = policyStateURL.flatMap(Self.loadPolicyState) ?? AutoSortPolicyState()
        self.onMovedCallback = onMoved
    }

    public func setLayer2(_ classifier: Layer2Classifier?) async {
        layer2Revision += 1
        let revision = layer2Revision
        let old = layer2
        layer2 = nil
        await old?.invalidate()
        guard revision == layer2Revision else { await classifier?.invalidate(); return }
        layer2 = classifier
    }

    public func setConfiguration(_ newConfig: Layer1Configuration) {
        self.configuration = newConfig
    }

    public func setOnMoved(_ handler: (@Sendable (MoveResult) async -> Void)?) {
        self.onMovedCallback = handler
    }

    public func currentPolicyState() -> AutoSortPolicyState {
        policyState
    }

    /// Captures existing top-level files as baseline clutter so they are never auto-sorted (D4).
    public func captureBaseline(in rootURL: URL) {
        let children = topLevelEntries(in: rootURL)
        for child in children {
            if case .success = ScopeFilter.inspectCandidate(child, in: rootURL) {
                policyState.baselinePaths.insert(Self.canonicalPath(child))
            }
        }
        savePolicyState()
    }

    public func isAutoSortEligible(for fileURL: URL) -> Bool {
        let rootPath = Self.canonicalPath(fileURL.deletingLastPathComponent())
        guard policyState.hasCompletedFirstPreviewSweep,
              policyState.isRootApproved(rootPath) else { return false }
        return !policyState.baselinePaths.contains(Self.canonicalPath(fileURL))
    }

    /// Pure dry-run preview of all top-level candidates in `rootURL`.
    /// Performs zero disk writes and creates zero folders.
    public func preview(
        in rootURL: URL,
        waitForStability: Bool = true,
        now: Date? = nil
    ) async -> SweepPlan {
        let children = topLevelEntries(in: rootURL)
        return await buildPlan(for: children, in: rootURL, waitForStability: waitForStability, now: now, useAI: true)
    }

    /// Plans a single arriving file if eligible under D4 (after first preview, non-baseline).
    public func planAutoSortItem(
        at fileURL: URL,
        in rootURL: URL,
        waitForStability: Bool = true,
        now: Date? = nil
    ) async -> SweepPlan? {
        guard isAutoSortEligible(for: fileURL) else { return nil }
        let plan = await buildPlan(for: [fileURL], in: rootURL, waitForStability: waitForStability, now: now, useAI: false)
        guard !plan.items.isEmpty else { return nil }
        return plan
    }

    /// Rechecks eligible new files in one already-approved root. Existing baseline files remain untouched.
    public func autoSortNewFiles(in rootURL: URL) async -> [SweepApplyResult] {
        guard policyState.hasCompletedFirstPreviewSweep,
              policyState.isRootApproved(Self.canonicalPath(rootURL)) else { return [] }
        // Restore exclusions must survive a restart. If the journal cannot be read,
        // fail closed instead of sorting files whose history is unknown.
        guard !(await mover.journal.hasPendingRestore()),
              let entries = try? await mover.journal.entries(),
              !entries.contains(where: { $0.status == .pending }) else { return [] }
        for entry in entries where entry.status == .restored {
            if let path = entry.restoredPath { policyState.baselinePaths.insert(Self.canonicalPath(URL(fileURLWithPath: path))) }
        }
        savePolicyState()
        var results: [SweepApplyResult] = []
        for file in topLevelEntries(in: rootURL) {
            guard let plan = await planAutoSortItem(at: file, in: rootURL) else { continue }
            results.append(await apply(plan, markFirstPreviewComplete: false))
        }
        return results
    }

    /// Executes an approved `SweepPlan`, re-validating `SafetyGate` and file fingerprints before each move.
    public func apply(
        _ plan: SweepPlan,
        approvedExistingFolders: Set<URL> = [],
        markFirstPreviewComplete: Bool = true
    ) async -> SweepApplyResult {
        for folder in approvedExistingFolders {
            guard let item = plan.items.first(where: { $0.destinationDirectory.path == folder.path && $0.requiresFolderApproval }),
                  let identity = item.previewFolderIdentity else { continue }
            await mover.approvePreviewFolder(folder, identity: identity)
        }

        var moved: [MoveResult] = []
        var skippedExcluded: [SweepPlanItem] = []
        var skippedGateOrChanged: [SkippedPlanItem] = []
        var skippedAwaitingApproval: [SweepPlanItem] = []
        var failures: [SweepFailure] = []

        for item in plan.items {
            guard item.isIncluded else {
                skippedExcluded.append(item)
                continue
            }

            // Re-run safety gate & verify fingerprint hasn't changed since Preview.
            let decision = await safetyGate.evaluateOnce(url: item.sourceURL, in: plan.rootURL)
            guard case .ready(let currentFP, _) = decision else {
                skippedGateOrChanged.append(SkippedPlanItem(
                    sourceURL: item.sourceURL,
                    reason: Self.describeDecision(decision)
                ))
                continue
            }
            guard currentFP == item.fingerprint else {
                skippedGateOrChanged.append(SkippedPlanItem(
                    sourceURL: item.sourceURL,
                    reason: "File changed after preview"
                ))
                continue
            }

            do {
                let outcome = try await mover.move(
                    sourceURL: item.sourceURL,
                    toDirectory: item.destinationDirectory,
                    batchID: plan.id,
                    reason: item.reason,
                    sourceApp: item.sourceApp,
                    tag: item.tag,
                    expectedFingerprint: item.fingerprint
                )
                switch outcome {
                case .moved(let result):
                    await metadataStore.recordMove(
                        from: result.sourceURL,
                        to: result.destinationURL,
                        fingerprint: result.fingerprint
                    )
                    await onMovedCallback?(result)
                    moved.append(result)
                case .requiresFolderApproval:
                    skippedAwaitingApproval.append(item)
                }
            } catch {
                let needsRecovery: Bool
                if case UndoJournalError.recoveryRequired = error { needsRecovery = true } else { needsRecovery = false }
                failures.append(SweepFailure(item: item, errorDescription: error.localizedDescription, recoveryRequired: needsRecovery))
            }
        }

        let canonicalRoot = Self.canonicalPath(plan.rootURL)
        if markFirstPreviewComplete && (!policyState.hasCompletedFirstPreviewSweep || !policyState.isRootApproved(canonicalRoot)) {
            policyState.hasCompletedFirstPreviewSweep = true
            if policyState.approvedRootPath == nil {
                policyState.approvedRootPath = canonicalRoot
            }
            policyState.approvedRootPaths.insert(canonicalRoot)
            // Refresh baseline protection only for this root so other watched roots keep theirs.
            policyState.baselinePaths = policyState.baselinePaths.filter {
                Self.canonicalPath(URL(fileURLWithPath: $0).deletingLastPathComponent()) != canonicalRoot
            }
            // Any remaining loose baseline files stay protected from future auto-sort.
            captureBaseline(in: plan.rootURL)
        }

        return SweepApplyResult(
            batchID: plan.id,
            moved: moved,
            skippedExcluded: skippedExcluded,
            skippedGateOrChanged: skippedGateOrChanged,
            skippedAwaitingFolderApproval: skippedAwaitingApproval,
            failures: failures
        )
    }

    // MARK: - Internal Planning

    private func buildPlan(
        for candidates: [URL],
        in rootURL: URL,
        waitForStability: Bool,
        now: Date?,
        useAI: Bool
    ) async -> SweepPlan {
        let pass1Time = now ?? Date()
        var pass1Decisions: [(URL, SafetyDecision)] = []
        pass1Decisions.reserveCapacity(candidates.count)
        var unstableURLs: [URL] = []

        for url in candidates {
            let decision = await safetyGate.evaluateOnce(url: url, in: rootURL, now: pass1Time)
            pass1Decisions.append((url, decision))
            if case .wait(.unstableSizeOrTime) = decision {
                unstableURLs.append(url)
            }
        }

        var decisionsByPath: [String: SafetyDecision] = Dictionary(
            uniqueKeysWithValues: pass1Decisions.map { (Self.canonicalPath($0.0), $0.1) }
        )

        if waitForStability, !unstableURLs.isEmpty, safetyGate.configuration.stabilitySamples > 1 {
            let interval = safetyGate.configuration.stabilityInterval
            let samplesNeeded = safetyGate.configuration.stabilitySamples - 1
            for sampleIdx in 0..<samplesNeeded {
                let sleepSeconds = interval > 0 ? interval + 0.005 : 0
                let nanos = UInt64(max(0, sleepSeconds) * 1_000_000_000)
                if nanos > 0 {
                    try? await Task.sleep(nanoseconds: nanos)
                }
                let evalTime = now.map { $0.addingTimeInterval(TimeInterval(sampleIdx + 1) * (interval + 0.001)) } ?? Date()
                for url in unstableURLs {
                    let key = Self.canonicalPath(url)
                    let updated = await safetyGate.evaluateOnce(url: url, in: rootURL, now: evalTime)
                    decisionsByPath[key] = updated
                }
            }
        }

        var items: [SweepPlanItem] = []
        var skipped: [SkippedPlanItem] = []
        var unapprovedFolders: [URL] = []
        var seenUnapprovedPaths = Set<String>()
        let fm = FileManager.default

        for url in candidates {
            let key = Self.canonicalPath(url)
            guard let decision = decisionsByPath[key] else { continue }

            guard case .ready(let fingerprint, _) = decision else {
                skipped.append(SkippedPlanItem(sourceURL: url, reason: Self.describeDecision(decision)))
                continue
            }

            let metadata = await metadataStore.captureFromDisk(url: url, persist: false)
            let layer1 = Layer1Classifier.classify(fileURL: url, metadata: metadata, configuration: configuration)
            let folders = Array(configuration.extensionFolders.values) + Array(configuration.domainFolders.values) + configuration.filenamePatterns.map(\.destinationFolder) + configuration.userRules.map(\.destinationFolder)
            // AI suggestions require an explicit preview until the accuracy gate passes.
            let suggestion = useAI ? await layer2?.classify(fileURL: url, metadata: metadata, layer1: layer1, folders: folders) : nil
            guard let match = suggestion ?? layer1 else {
                skipped.append(SkippedPlanItem(sourceURL: url, reason: "No matching rule"))
                continue
            }

            let destinationDir = rootURL.appendingPathComponent(match.destinationFolder, isDirectory: true)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: destinationDir.path, isDirectory: &isDir)
            let isApproved = await mover.isExistingFolderApproved(destinationDir)
            let needsApproval = exists && isDir.boolValue && !isApproved

            if needsApproval {
                let folderCanonical = Self.canonicalPath(destinationDir)
                if seenUnapprovedPaths.insert(folderCanonical).inserted {
                    unapprovedFolders.append(destinationDir)
                }
            }

            items.append(SweepPlanItem(
                sourceURL: url,
                destinationDirectory: destinationDir,
                destinationFolderName: match.destinationFolder,
                reason: match.reason,
                fingerprint: fingerprint,
                sourceApp: metadata.sourceApp,
                tag: metadata.tag,
                requiresFolderApproval: needsApproval,
                isIncluded: true
            ))
        }

        return SweepPlan(
            rootURL: rootURL,
            createdAt: pass1Time,
            items: items,
            skipped: skipped,
            unapprovedExistingFolders: unapprovedFolders
        )
    }

    private func topLevelEntries(in rootURL: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }
        return children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func describeDecision(_ decision: SafetyDecision) -> String {
        switch decision {
        case .ready:
            return "Ready"
        case .restoredExcluded:
            return "Restored file excluded from auto-sort"
        case .skip(let reason):
            switch reason {
            case .notDirectChild: return "Outside watched folder"
            case .missing: return "File missing"
            case .directoryOrBundle: return "Directory or bundle untouched"
            case .hiddenDotfile: return "Hidden file ignored"
            case .symlink: return "Symlink ignored"
            case .finderAlias: return "Finder alias ignored"
            case .emptyFile: return "Empty 0-byte file ignored"
            case .lockedFile: return "Locked file ignored"
            case .iCloudPlaceholder: return "iCloud placeholder ignored"
            case .torrentStaging: return "Active torrent staging excluded"
            case .nonRegularFile: return "Not a regular file"
            }
        case .wait(let reason):
            switch reason {
            case .partialExtension, .partialSibling: return "Active download"
            case .engineInFlight: return "Download finalizing"
            case .openFileHandle: return "File open in another process"
            case .fileLocked: return "File locked"
            case .unstableSizeOrTime: return "File size still changing"
            case .coolingDown: return "Cooling down after write"
            case .held: return "Held by CLI/API"
            }
        }
    }

    private func savePolicyState() {
        guard let policyStateURL else { return }
        try? FileManager.default.createDirectory(
            at: policyStateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(policyState) {
            try? data.write(to: policyStateURL, options: .atomic)
        }
    }

    private static func loadPolicyState(from url: URL) -> AutoSortPolicyState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AutoSortPolicyState.self, from: data)
    }

    private static func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent).path
    }
}
