import Darwin
import Foundation
import os

/// Timing/validation diagnostics for bulk sort passes (preview/apply).
/// Replay a run with: log show --predicate 'subsystem == "com.siddhanth.holen"'
private let sortLog = Logger(subsystem: "com.siddhanth.holen", category: "sort")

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
    /// Plain-language one-liner shown in Tidy preview and History.
    public let whyLine: String
    /// Replacement filename when Smart Rename applies; nil keeps the original.
    public let destinationFileName: String?
    /// Finder tags to add after a successful move.
    public let applyTags: [String]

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
        isIncluded: Bool = true,
        whyLine: String = "",
        destinationFileName: String? = nil,
        applyTags: [String] = []
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.destinationDirectory = destinationDirectory
        self.proposedDestinationURL = destinationDirectory.appendingPathComponent(destinationFileName ?? sourceURL.lastPathComponent)
        self.destinationFolderName = destinationFolderName
        self.reason = reason
        self.fingerprint = fingerprint
        self.sourceApp = sourceApp
        self.tag = tag
        self.previewFolderIdentity = ExclusiveMover.folderIdentity(destinationDirectory)
        self.requiresFolderApproval = requiresFolderApproval
        self.isIncluded = isIncluded
        self.whyLine = whyLine
        self.destinationFileName = destinationFileName
        self.applyTags = applyTags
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

/// Existing files remain protected after onboarding or an explicit Preview Sweep.
public struct AutoSortPolicyState: Codable, Equatable, Sendable {
    public var hasCompletedFirstPreviewSweep: Bool
    public var baselinePaths: Set<String>
    public var approvedRootPath: String?
    public var approvedRootPaths: Set<String>
    fileprivate var baselineRootIDs: [String: String] = [:]
    fileprivate var baselineFileIDs: [String: Set<String>] = [:]
    fileprivate var categoryTargets: [String: [String: String]] = [:]
    /// Confirmed catch-all folder per root (the onboarding "Others"),
    /// keyed by canonical root path. Absent = unknown files stay put.
    public var othersFolderByRoot: [String: String] = [:]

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
        baselineRootIDs = try container.decodeIfPresent([String: String].self, forKey: .baselineRootIDs) ?? [:]
        baselineFileIDs = try container.decodeIfPresent([String: Set<String>].self, forKey: .baselineFileIDs) ?? [:]
        categoryTargets = try container.decodeIfPresent([String: [String: String]].self, forKey: .categoryTargets) ?? [:]
        othersFolderByRoot = try container.decodeIfPresent([String: String].self, forKey: .othersFolderByRoot) ?? [:]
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
    private var aiForAutomaticSort = false
    private var rulesRevision = 0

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

    public func setLayer2(_ classifier: Layer2Classifier?, allowAutomatic: Bool = false) async {
        layer2Revision += 1
        let revision = layer2Revision
        let old = layer2
        layer2 = nil
        await old?.invalidate()
        guard revision == layer2Revision else { await classifier?.invalidate(); return }
        layer2 = classifier
        aiForAutomaticSort = allowAutomatic
    }

    public func setConfiguration(_ newConfig: Layer1Configuration) {
        self.configuration = newConfig
        rulesRevision += 1
    }

    public func setOnMoved(_ handler: (@Sendable (MoveResult) async -> Void)?) {
        self.onMovedCallback = handler
    }

    public func confirmedFolderNames(in root: URL) -> [String] {
        let canonical = root.resolvingSymlinksInPath().path
        guard isRootEnabled(root) else { return [] }
        return Array(Set(policyState.categoryTargets[canonical]?.values ?? Dictionary<String, String>().values)).sorted()
    }

    public func currentPolicyState() -> AutoSortPolicyState {
        policyState
    }

    /// Called only from explicit folder setup. A failed read or write leaves the root inactive.
    @discardableResult
    public func enableNewArrivals(in rootURL: URL) throws -> Int {
        let root = rootURL.resolvingSymlinksInPath()
        guard let rootID = Self.baselineIdentity(of: root, type: S_IFDIR) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        if let previous = policyState.baselineRootIDs[root.path],
           Self.baselineIdentityMatches(saved: previous, current: rootID) {
            return children.filter { policyState.baselinePaths.contains(Self.canonicalPath($0)) }.count
        }

        let paths = children.map { root.path + "/" + $0.lastPathComponent }
        let ids = Set(children.compactMap { Self.baselineIdentity(of: $0, type: S_IFREG) })
        guard Self.baselineIdentity(of: rootURL.resolvingSymlinksInPath(), type: S_IFDIR) == rootID else {
            throw CocoaError(.fileReadUnknown)
        }

        var updated = policyState
        updated.baselinePaths.formUnion(paths)
        updated.baselineFileIDs[root.path, default: []].formUnion(ids)
        if let previousID = updated.baselineRootIDs[root.path], previousID != rootID {
            updated.categoryTargets.removeValue(forKey: root.path)
        }
        updated.baselineRootIDs[root.path] = rootID
        try persistPolicyState(updated)
        policyState = updated
        return children.count
    }

    public func discoverCategories(in url: URL, using model: Layer2Classifier? = nil) async throws -> CategoryReview {
        let root = url.resolvingSymlinksInPath()
        guard let rootID = Self.baselineIdentity(of: root, type: S_IFDIR),
              let savedRootID = policyState.baselineRootIDs[root.path],
              Self.baselineIdentityMatches(saved: savedRootID, current: rootID) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let sample = try CategorySample(root: root)
        let proposed = sample.names.isEmpty ? [] : await model?.discoverCategories(from: sample.names) ?? []
        let modelSuggestions = CategorySuggestions.validated(proposed)
        let subjectSuggestions = modelSuggestions.isEmpty ? sample.fallback : modelSuggestions
        // Zero-setup starter pack: Tier 1 by-type homes plus the default
        // subject folders are always offered (pre-ticked in onboarding);
        // model/fallback discoveries are merged after them. Models joins
        // the pack only when the sample actually contains model files.
        var suggestions = CategorySuggestions.starterCoreFolders
        var seen = Set(suggestions.map(CategorySuggestions.normalizedKey))
        func appendIfNew(_ name: String) {
            guard seen.insert(CategorySuggestions.normalizedKey(name)).inserted else { return }
            suggestions.append(name)
        }
        for subject in CategorySuggestions.starterSubjectFolders { appendIfNew(subject) }
        if sample.hasModelFiles { appendIfNew("Models") }
        for subject in subjectSuggestions { appendIfNew(subject) }
        suggestions = Array(suggestions.prefix(CategorySuggestions.maximumStarterFolders))
        return CategoryReview(
            suggestions: suggestions,
            usedModel: !modelSuggestions.isEmpty,
            root: root,
            rootID: rootID,
            existingFolders: sample.existingFolders
        )
    }

    /// The keys are presented suggestions and the values are their chosen folder names.
    public func confirmCategories(_ choices: [String: String], from review: CategoryReview) async throws {
        let names = Array(choices.values)
        guard Set(choices.keys).isSubset(of: Set(review.suggestions)),
              CategorySuggestions.validated(names, limit: names.count, allowTypeTitles: true).count == names.count,
              names.allSatisfy({ Layer1Classifier.sanitizeFolderName($0) == $0 }),
              Self.baselineIdentity(of: review.root, type: S_IFDIR) == review.rootID,
              let savedRootID = policyState.baselineRootIDs[review.root.path],
              Self.baselineIdentityMatches(saved: savedRootID, current: review.rootID) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        var approvals: [URL: ExclusiveMover.FolderIdentity] = [:]
        for name in names {
            let folder = review.root.appendingPathComponent(name, isDirectory: true)
            if let inspected = try? FileFingerprint.inspect(folder) {
                guard inspected.stat.st_mode & S_IFMT == S_IFDIR,
                      let identity = review.existingIdentity(for: name),
                      identity == ExclusiveMover.folderIdentity(folder) else {
                    throw CocoaError(.fileWriteFileExists)
                }
                approvals[folder] = identity
            }
        }
        try await mover.approveReviewedFolders(approvals)
        var updated = policyState
        updated.categoryTargets[review.root.path] = choices
        try persistPolicyState(updated)
        policyState = updated
        rulesRevision += 1
    }

    /// Full-root, read-only census for the first-run sort step. Requires
    /// the same baseline `enableNewArrivals` snapshot as category
    /// discovery, so a denied folder read fails instead of guessing.
    public func firstRunCensus(
        in url: URL,
        now: Date = Date(),
        protectedPaths: Set<String> = [],
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) throws -> FirstRunCensus {
        let root = url.resolvingSymlinksInPath()
        guard let rootID = Self.baselineIdentity(of: root, type: S_IFDIR),
              let savedRootID = policyState.baselineRootIDs[root.path],
              Self.baselineIdentityMatches(saved: savedRootID, current: rootID) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var protected = Set(protectedPaths.map {
            URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path
        })
        // Holen running from inside this folder must never sort itself
        // or its own disk image away.
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        if bundlePath.hasPrefix(root.path + "/") {
            protected.insert(bundlePath)
            for name in ["Holen.dmg", "Holen-Internal.dmg", "Holen.zip", "Holen.app"] {
                protected.insert(root.appendingPathComponent(name).path)
            }
        }
        var census = try FirstRunCensusBuilder.census(
            in: root, configuration: configuration, now: now, protectedCanonicalPaths: protected
        )
        census.rootID = rootID
        return census
    }

    /// Persists the first-run folder choices from the sort step:
    /// classifier-destination -> chosen folder mappings, the confirmed
    /// Others catch-all (nil removes it), and approval for ticked
    /// folders that already exist in the root (ticking the row is the
    /// approval). Validates against the census-time folder identities.
    public func confirmFirstRunFolders(
        census: FirstRunCensus,
        mappings: [String: String],
        othersFolderName: String?,
        tickedExistingFolderNames: [String]
    ) async throws {
        let root = census.rootURL
        var names = Array(mappings.values)
        if let othersFolderName { names.append(othersFolderName) }
        guard Self.baselineIdentity(of: root, type: S_IFDIR) == census.rootID,
              policyState.baselineRootIDs[root.path] == census.rootID,
              mappings.keys.allSatisfy({ Layer1Classifier.sanitizeFolderName($0) == $0 }),
              CategorySuggestions.validated(names, limit: max(names.count, 1), allowTypeTitles: true).count == names.count,
              names.allSatisfy({ Layer1Classifier.sanitizeFolderName($0) == $0 }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var approvals: [URL: ExclusiveMover.FolderIdentity] = [:]
        for name in tickedExistingFolderNames {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let identity = census.existingFolderIdentities[name]
                ?? census.existingFolderIdentities.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
            guard let identity, ExclusiveMover.folderIdentity(folder) == identity else {
                throw CocoaError(.fileWriteFileExists)
            }
            approvals[folder] = identity
        }
        try await mover.approveReviewedFolders(approvals)
        var updated = policyState
        updated.categoryTargets[root.path] = mappings
        if let othersFolderName {
            updated.othersFolderByRoot[root.path] = othersFolderName
        } else {
            updated.othersFolderByRoot.removeValue(forKey: root.path)
        }
        try persistPolicyState(updated)
        policyState = updated
        rulesRevision += 1
    }

    public func othersFolderName(in root: URL) -> String? {
        policyState.othersFolderByRoot[root.resolvingSymlinksInPath().path]
    }

    private static func baselineIdentity(of url: URL, type: mode_t) -> String? {
        guard let (fp, info) = try? FileFingerprint.inspect(url), info.st_mode & S_IFMT == type else { return nil }
        return "\(fp.volumeID):\(fp.inode):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    /// Matches a persisted `dev:ino:birthtimeSec:birthtimeNsec` identity against
    /// a live one. macOS APFS reassigns `st_dev` dynamically across reboots, so
    /// comparing `(ino, birthtimeSec, birthtimeNsec)` keeps auto-sorting alive
    /// across restarts while still catching deleted/replaced folders or files.
    static func baselineIdentityMatches(saved: String, current: String) -> Bool {
        if saved == current { return true }
        let savedParts = saved.split(separator: ":")
        let currentParts = current.split(separator: ":")
        guard savedParts.count == 4, currentParts.count == 4 else { return false }
        return savedParts[1] == currentParts[1]
            && savedParts[2] == currentParts[2]
            && savedParts[3] == currentParts[3]
    }

    private func isRootEnabled(_ url: URL) -> Bool {
        let root = url.resolvingSymlinksInPath()
        if let expected = policyState.baselineRootIDs[root.path] {
            guard let current = Self.baselineIdentity(of: root, type: S_IFDIR) else { return false }
            return Self.baselineIdentityMatches(saved: expected, current: current)
        }
        return policyState.hasCompletedFirstPreviewSweep && policyState.isRootApproved(root.path)
    }

    public func isAutoSortEligible(for fileURL: URL) -> Bool {
        let root = fileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        guard isRootEnabled(root), !policyState.baselinePaths.contains(Self.canonicalPath(fileURL)) else { return false }
        if let id = Self.baselineIdentity(of: fileURL, type: S_IFREG),
           let savedIDs = policyState.baselineFileIDs[root.path],
           savedIDs.contains(where: { Self.baselineIdentityMatches(saved: $0, current: id) }) {
            return false
        }
        return true
    }

    /// Pure dry-run preview of all top-level candidates in `rootURL`.
    /// Performs zero disk writes and creates zero folders.
    public func preview(
        in rootURL: URL,
        waitForStability: Bool = true,
        now: Date? = nil,
        useAI: Bool = true,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> SweepPlan {
        let children = topLevelEntries(in: rootURL)
        return await buildPlan(for: children, in: rootURL, waitForStability: waitForStability, now: now, useAI: useAI, onProgress: onProgress)
    }

    /// Plans a single arriving file after an explicit baseline snapshot or an approved sweep.
    public func planAutoSortItem(
        at fileURL: URL,
        in rootURL: URL,
        waitForStability: Bool = true,
        now: Date? = nil
    ) async -> SweepPlan? {
        guard isAutoSortEligible(for: fileURL) else { return nil }
        let revision = layer2Revision
        let rules = rulesRevision
        let plan = await buildPlan(for: [fileURL], in: rootURL, waitForStability: waitForStability, now: now, useAI: aiForAutomaticSort)
        guard revision == layer2Revision, rules == rulesRevision, isAutoSortEligible(for: fileURL), !plan.items.isEmpty else { return nil }
        return plan
    }

    /// Rechecks eligible new files in one already-approved root. Existing baseline files remain untouched.
    public func autoSortNewFiles(in rootURL: URL) async -> [SweepApplyResult] {
        guard isRootEnabled(rootURL) else { return [] }
        // Restore exclusions must survive a restart. If the journal cannot be read,
        // fail closed instead of sorting files whose history is unknown.
        guard !(await mover.journal.hasPendingRestore()),
              let entries = try? await mover.journal.entries(),
              !entries.contains(where: { $0.status == .pending }) else { return [] }
        for entry in entries where entry.status == .restored {
            if let path = entry.restoredPath { policyState.baselinePaths.insert(Self.canonicalPath(URL(fileURLWithPath: path))) }
        }
        try? persistPolicyState(policyState)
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
        markFirstPreviewComplete: Bool = true,
        onProgress: (@Sendable (_ completed: Int, _ total: Int, _ justMoved: String?) -> Void)? = nil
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
        let progressTotal = plan.items.count(where: \.isIncluded)
        var progressCompleted = 0
        // Batch the G4 check like preview does, refreshing periodically so a
        // file opened mid-apply is still caught. `nil` = exact per-file scan.
        let applyStart = Date()
        let snapshotStart = Date()
        var openSnapshot = plan.items.count > 8 ? SafetyGate.validatedOpenSnapshot() : nil
        var openSnapshotRefreshDeadline = Date().addingTimeInterval(15)
        sortLog.notice("apply start items=\(plan.items.count) snapshotValid=\(openSnapshot != nil) snapshotMs=\(Int(Date().timeIntervalSince(snapshotStart) * 1000))")
        func reportProgress(justMoved: String?) {
            progressCompleted += 1
            onProgress?(progressCompleted, progressTotal, justMoved)
        }

        for item in plan.items {
            guard item.isIncluded else {
                skippedExcluded.append(item)
                continue
            }

            if openSnapshot != nil, Date() > openSnapshotRefreshDeadline {
                openSnapshot = SafetyGate.validatedOpenSnapshot() ?? openSnapshot
                openSnapshotRefreshDeadline = Date().addingTimeInterval(15)
            }
            // Re-run safety gate & verify fingerprint hasn't changed since Preview.
            let decision = await safetyGate.evaluateOnce(url: item.sourceURL, in: plan.rootURL, openSnapshot: openSnapshot)
            guard case .ready(let currentFP, _) = decision else {
                skippedGateOrChanged.append(SkippedPlanItem(
                    sourceURL: item.sourceURL,
                    reason: Self.describeDecision(decision)
                ))
                reportProgress(justMoved: nil)
                continue
            }
            guard currentFP == item.fingerprint else {
                skippedGateOrChanged.append(SkippedPlanItem(
                    sourceURL: item.sourceURL,
                    reason: "File changed after preview"
                ))
                reportProgress(justMoved: nil)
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
                    expectedFingerprint: item.fingerprint,
                    desiredFileName: item.destinationFileName,
                    whyLine: item.whyLine.isEmpty ? item.reason : item.whyLine
                )
                switch outcome {
                case .moved(let result):
                    await metadataStore.recordMove(
                        from: result.sourceURL,
                        to: result.destinationURL,
                        fingerprint: result.fingerprint
                    )
                    if !item.applyTags.isEmpty {
                        var values = URLResourceValues()
                        let existing = (try? result.destinationURL.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                        var merged = existing
                        for tag in item.applyTags where !merged.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                            merged.append(tag)
                        }
                        if merged != existing, #available(macOS 26.0, *) {
                            values.tagNames = merged
                            var destinationURL = result.destinationURL
                            try? destinationURL.setResourceValues(values)
                        }
                    }
                    await onMovedCallback?(result)
                    moved.append(result)
                    reportProgress(justMoved: "\(item.sourceURL.lastPathComponent) \u{2192} \(item.destinationFolderName)")
                case .requiresFolderApproval:
                    skippedAwaitingApproval.append(item)
                    reportProgress(justMoved: nil)
                }
            } catch {
                let needsRecovery: Bool
                if case UndoJournalError.recoveryRequired = error { needsRecovery = true } else { needsRecovery = false }
                failures.append(SweepFailure(item: item, errorDescription: error.localizedDescription, recoveryRequired: needsRecovery))
                reportProgress(justMoved: nil)
            }
        }

        let canonicalRoot = plan.rootURL.resolvingSymlinksInPath().path
        if markFirstPreviewComplete && (!policyState.hasCompletedFirstPreviewSweep || !policyState.isRootApproved(canonicalRoot)) {
            // Legacy explicit sweeps also enable the folder. Preserve any onboarding
            // baseline instead of adding new arrivals from an already-enabled root.
            if (try? enableNewArrivals(in: plan.rootURL)) != nil {
                var updated = policyState
                updated.hasCompletedFirstPreviewSweep = true
                updated.approvedRootPath = updated.approvedRootPath ?? canonicalRoot
                updated.approvedRootPaths.insert(canonicalRoot)
                if (try? persistPolicyState(updated)) != nil { policyState = updated }
            }
        }

        sortLog.notice("apply done moved=\(moved.count) failures=\(failures.count) gateSkipped=\(skippedGateOrChanged.count) totalMs=\(Int(Date().timeIntervalSince(applyStart) * 1000))")
        return SweepApplyResult(
            batchID: plan.id,
            moved: moved,
            skippedExcluded: skippedExcluded,
            skippedGateOrChanged: skippedGateOrChanged,
            skippedAwaitingFolderApproval: skippedAwaitingApproval,
            failures: failures
        )
    }

    public struct ReviewedMoveOutcome: Sendable {
        public let result: MoveResult
        public let draftRule: ClassificationRule
        public init(result: MoveResult, draftRule: ClassificationRule) {
            self.result = result
            self.draftRule = draftRule
        }
    }

    public enum ReviewedMoveError: LocalizedError, Sendable {
        case notReady(String)
        case awaitingFolderApproval
        case moveFailed(String)
        public var errorDescription: String? {
            switch self {
            case .notReady(let reason): reason
            case .awaitingFolderApproval: "That folder needs approval in Tidy first."
            case .moveFailed(let message): message
            }
        }
    }

    /// Folders a reviewed (triage) move may target: confirmed targets plus
    /// Tier 1 homes under their renamed names, de-duplicated in order.
    public func allowedFolders(in rootURL: URL) -> [String] {
        let canonical = rootURL.resolvingSymlinksInPath().path
        let tier1 = Layer1Configuration.tier1FolderNames(mediaEnabled: configuration.mediaFoldersEnabled)
        var folders: [String] = []
        var seen = Set<String>()
        func append(_ name: String) {
            if seen.insert(name.lowercased()).inserted { folders.append(name) }
        }
        if let targets = policyState.categoryTargets[canonical] {
            for name in targets.values { append(name) }
            for name in tier1 { append(targets[name] ?? name) }
        } else {
            for name in tier1 + CategorySuggestions.starterSubjectFolders + ["Models"] { append(name) }
        }
        return folders
    }

    /// Moves one skipped file to a user-picked folder through the same
    /// safety-gated apply path, and returns a starter rule for next time.
    public func applyReviewedMove(sourceURL: URL, rootURL: URL, destinationFolder: String) async throws -> ReviewedMoveOutcome {
        let destination = Layer1Classifier.sanitizeFolderName(destinationFolder) ?? "Documents"
        let metadata = await metadataStore.captureFromDisk(url: sourceURL, persist: false)
        let decision = await safetyGate.evaluateOnce(url: sourceURL, in: rootURL)
        guard case .ready(let fingerprint, _) = decision else {
            throw ReviewedMoveError.notReady(Self.describeDecision(decision))
        }
        let item = SweepPlanItem(
            sourceURL: sourceURL,
            destinationDirectory: rootURL.appendingPathComponent(destination, isDirectory: true),
            destinationFolderName: destination,
            reason: "Reviewed by you",
            fingerprint: fingerprint,
            sourceApp: metadata.sourceApp,
            tag: metadata.tag,
            whyLine: "You chose \(destination) in review"
        )
        let plan = SweepPlan(rootURL: rootURL, items: [item])
        let outcome = await apply(plan, markFirstPreviewComplete: false)
        if let moved = outcome.moved.first {
            let draft = ReviewTriage.draftRule(fileName: sourceURL.lastPathComponent, sourceDomain: metadata.primaryDomain, destinationFolder: destination)
            return ReviewedMoveOutcome(result: moved, draftRule: draft)
        }
        if !outcome.skippedAwaitingFolderApproval.isEmpty {
            throw ReviewedMoveError.awaitingFolderApproval
        }
        if let failure = outcome.failures.first {
            throw ReviewedMoveError.moveFailed(failure.errorDescription)
        }
        throw ReviewedMoveError.notReady("File changed after preview")
    }

    // MARK: - Internal Planning

    private func buildPlan(
        for candidates: [URL],
        in rootURL: URL,
        waitForStability: Bool,
        now: Date?,
        useAI: Bool,
        onProgress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> SweepPlan {
        let planStart = Date()
        let pass1Time = now ?? Date()
        // Bulk passes batch the G4 open-handle check into one snapshot;
        // per-file proc scans cost ~0.17s each and froze preview on
        // real-world folder sizes (335 files ≈ 57s of silent spinning).
        let snapshotStart = Date()
        let openSnapshot = candidates.count > 8 ? SafetyGate.validatedOpenSnapshot() : nil
        sortLog.notice("buildPlan start candidates=\(candidates.count) snapshotValid=\(openSnapshot != nil) snapshotMs=\(Int(Date().timeIntervalSince(snapshotStart) * 1000))")
        var pass1Decisions: [(URL, SafetyDecision)] = []
        pass1Decisions.reserveCapacity(candidates.count)
        var unstableURLs: [URL] = []

        for url in candidates {
            let decision = await safetyGate.evaluateOnce(url: url, in: rootURL, now: pass1Time, openSnapshot: openSnapshot)
            pass1Decisions.append((url, decision))
            // Projected total assumes every file needs a stability re-check;
            // pass 2 then reports against the real (smaller) total.
            onProgress?(pass1Decisions.count, candidates.count * 2)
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
                for (pass2Index, url) in unstableURLs.enumerated() {
                    let key = Self.canonicalPath(url)
                    let updated = await safetyGate.evaluateOnce(url: url, in: rootURL, now: evalTime, openSnapshot: openSnapshot)
                    decisionsByPath[key] = updated
                    onProgress?(candidates.count + pass2Index + 1, candidates.count + unstableURLs.count)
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
            let rulesMatch = Layer1Classifier.classify(fileURL: url, metadata: metadata, configuration: configuration)
            // Media off: video/audio files get no Media folders and must
            // not fall through to Layer 2, which can only guess (live QA
            // caught an mp4 misfiled into Images). They tidy into the
            // confirmed catch-all (Others) instead of stranding in the
            // Downloads root; without a confirmed Others they stay put.
            // An explicit user rule matching this file still wins.
            let isUserRuleMatch = rulesMatch.map { if case .userRule = $0.source { return true }; return false } ?? false
            if !configuration.mediaFoldersEnabled,
               Layer1Configuration.mediaFileExtensions.contains(url.pathExtension.lowercased()),
               !isUserRuleMatch {
                let rootKey = rootURL.resolvingSymlinksInPath().path
                if let othersFolder = policyState.othersFolderByRoot[rootKey] {
                    let destinationDir = rootURL.appendingPathComponent(othersFolder, isDirectory: true)
                    var isDir: ObjCBool = false
                    let destExists = fm.fileExists(atPath: destinationDir.path, isDirectory: &isDir)
                    let destApproved = await mover.isExistingFolderApproved(destinationDir)
                    let needsApproval = destExists && isDir.boolValue && !destApproved
                    if needsApproval {
                        let folderCanonical = Self.canonicalPath(destinationDir)
                        if seenUnapprovedPaths.insert(folderCanonical).inserted {
                            unapprovedFolders.append(destinationDir)
                        }
                    }
                    items.append(SweepPlanItem(
                        sourceURL: url,
                        destinationDirectory: destinationDir,
                        destinationFolderName: othersFolder,
                        reason: "Everything else",
                        fingerprint: fingerprint,
                        sourceApp: metadata.sourceApp,
                        tag: metadata.tag,
                        requiresFolderApproval: needsApproval,
                        isIncluded: true,
                        whyLine: "Everything else",
                        destinationFileName: nil,
                        applyTags: []
                    ))
                } else {
                    skipped.append(SkippedPlanItem(sourceURL: url, reason: "Video and audio downloads are off — left in Downloads"))
                }
                continue
            }
            let targets = policyState.categoryTargets[rootURL.resolvingSymlinksInPath().path]
            let tier1Folders = Layer1Configuration.tier1FolderNames(mediaEnabled: configuration.mediaFoldersEnabled)
            let layer1: ClassificationMatch?
            if targets != nil, let match = rulesMatch, case .userRule = match.source {
                // A custom rule is an explicit user choice independent of onboarding.
                layer1 = match
            } else if let targets {
                layer1 = rulesMatch.flatMap { match in
                    // Tier 1 by-type homes stay active even when the user only
                    // confirmed subject folders, so confirming Projects or
                    // Invoices never strands PDFs/photos with no matching
                    // rule. A renamed Tier 1 home in targets wins.
                    if tier1Folders.contains(match.destinationFolder) {
                        let folder = targets[match.destinationFolder] ?? match.destinationFolder
                        return ClassificationMatch(destinationFolder: folder, reason: match.reason, source: match.source, ruleName: match.ruleName, applyTags: match.applyTags, renameStyle: match.renameStyle)
                    }
                    guard let folder = targets[match.destinationFolder] ??
                        targets.values.first(where: { $0 == match.destinationFolder }) else { return nil }
                    return ClassificationMatch(destinationFolder: folder, reason: match.reason, source: match.source, ruleName: match.ruleName, applyTags: match.applyTags, renameStyle: match.renameStyle)
                }
            } else {
                layer1 = rulesMatch
            }
            let folders: [String]
            if let targets {
                // The AI may refine into confirmed subject folders or Tier 1
                // homes (under their renamed names when the user chose them).
                var allFolders = Array(targets.values)
                for name in tier1Folders {
                    allFolders.append(targets[name] ?? name)
                }
                folders = allFolders
            } else {
                var defaults = Array(configuration.extensionFolders.values)
                defaults.append(contentsOf: configuration.domainFolders.values)
                defaults.append(contentsOf: configuration.filenamePatterns.map(\.destinationFolder))
                defaults.append(contentsOf: configuration.userRules.map(\.destinationFolder))
                folders = defaults
            }
            let suggestion = useAI ? await layer2?.classify(fileURL: url, metadata: metadata, layer1: layer1, folders: folders) : nil
            let match: ClassificationMatch
            if let resolved = suggestion ?? layer1 {
                match = resolved
            } else if rulesMatch == nil,
                      let othersFolder = policyState.othersFolderByRoot[rootURL.resolvingSymlinksInPath().path] {
                // Confirmed catch-all: only files no rule recognized go to
                // Others. Recognized-but-unticked (or unproposed) folders
                // stay in place instead of being swept into Others.
                match = ClassificationMatch(destinationFolder: othersFolder, reason: "Everything else", source: .other)
            } else {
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

            // Smart Rename: a matched rule's style wins; otherwise the
            // global opt-in applies the smart-title style. Generic names
            // only — user-named files are never renamed.
            let effectiveRenameStyle: RuleRenameStyle = match.renameStyle != .keepOriginalName
                ? match.renameStyle
                : (configuration.smartRenameEnabled ? .smartTitleForGenericNames : .keepOriginalName)
            var destinationFileName: String? = nil
            if effectiveRenameStyle != .keepOriginalName, FileUnderstanding.looksLikeGenericName(url.lastPathComponent) {
                let fileDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? pass1Time
                var aiTitle: String? = nil
                if effectiveRenameStyle == .smartTitleForGenericNames {
                    aiTitle = await FileUnderstanding.suggestedTitle(for: url, originHost: metadata.primaryDomain)
                }
                destinationFileName = SmartRename.destinationFileName(for: url, style: effectiveRenameStyle, date: fileDate, aiTitle: aiTitle)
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
                isIncluded: true,
                whyLine: match.whyLine,
                destinationFileName: destinationFileName,
                applyTags: match.applyTags
            ))
        }

        sortLog.notice("buildPlan done items=\(items.count) skipped=\(skipped.count) totalMs=\(Int(Date().timeIntervalSince(planStart) * 1000))")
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

    /// Plain, user-facing status for a gate decision. Kept jargon-free:
    /// says what is happening and that the file was left alone.
    static func describeDecision(_ decision: SafetyDecision) -> String {
        switch decision {
        case .ready:
            return "Ready to move"
        case .restoredExcluded:
            return "Restored earlier — Holen won't move it again automatically"
        case .skip(let reason):
            switch reason {
            case .notDirectChild: return "Not directly in the watched folder"
            case .missing: return "File is gone"
            case .directoryOrBundle: return "Folder or app bundle — untouched"
            case .hiddenDotfile: return "Hidden file — ignored"
            case .symlink: return "Link to another file — ignored"
            case .finderAlias: return "Finder shortcut — ignored"
            case .emptyFile: return "Empty file — ignored"
            case .lockedFile: return "Locked file — left untouched"
            case .iCloudPlaceholder: return "Only an iCloud placeholder — not downloaded yet"
            case .torrentStaging: return "Active torrent staging — excluded"
            case .nonRegularFile: return "Not a regular file — ignored"
            }
        case .wait(let reason):
            switch reason {
            case .partialExtension:
                return "Still downloading — a partial file is never moved"
            case .partialSibling:
                return "Still downloading — a temporary download file is beside it"
            case .engineInFlight:
                return "Download is finishing"
            case .openFileHandle:
                return "Open in another app — left untouched for now"
            case .fileLocked:
                return "Locked or in use — left untouched for now"
            case .unstableSizeOrTime:
                return "Still changing — Holen is waiting to see if it settles"
            case .coolingDown(let remaining, let hasEvidence):
                let seconds = max(1, Int(remaining.rounded(.up)))
                return hasEvidence
                    ? "Waiting a few seconds for the download to settle (about \(seconds)s left)"
                    : "Waiting longer to be sure the download finished (about \(seconds)s left)"
            case .held:
                return "Paused by another Holen request — will be checked again later"
            }
        }
    }

    private func persistPolicyState(_ state: AutoSortPolicyState) throws {
        guard let policyStateURL else { return }
        try FileManager.default.createDirectory(at: policyStateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: policyStateURL, options: .atomic)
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
