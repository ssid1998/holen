import Foundation

/// One evidence-backed folder proposed by the first-run census: a real
/// destination name, how many real files it would receive, and the two
/// newest real example filenames. Never proposed with zero files.
public struct FirstRunProposal: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let classifierDestinations: [String]
    public let count: Int
    public let examples: [String]
    public let isOthers: Bool
    public let isExistingFolder: Bool

    public init(id: String, name: String, classifierDestinations: [String], count: Int, examples: [String], isOthers: Bool, isExistingFolder: Bool) {
        self.id = id
        self.name = name
        self.classifierDestinations = classifierDestinations
        self.count = count
        self.examples = examples
        self.isOthers = isOthers
        self.isExistingFolder = isExistingFolder
    }
}

/// A top-level file the census counted but will not move in the first sort.
public struct FirstRunStayedItem: Equatable, Sendable {
    public let fileName: String
    public let reason: String

    public init(fileName: String, reason: String) {
        self.fileName = fileName
        self.reason = reason
    }
}

/// Read-only full-root census of a Downloads folder for first-run setup.
/// Invariant: totalFoundCount == sortableCount + stayedCount, where
/// sortable files are exactly those covered by proposals (up to nine
/// named folders plus Others, which also receives any overflow
/// categories beyond the cap). Existing
/// subfolders and their contents are never counted as files.
public struct FirstRunCensus: Equatable, Sendable {
    public let rootURL: URL
    public let totalFoundCount: Int
    public let sortableCount: Int
    public let stayedCount: Int
    public let existingFolderCount: Int
    public let proposals: [FirstRunProposal]
    public let stayedItems: [FirstRunStayedItem]
    public let isTruncated: Bool

    var existingFolderIdentities: [String: ExclusiveMover.FolderIdentity] = [:]
    var rootID: String = ""

    public init(
        rootURL: URL,
        totalFoundCount: Int,
        sortableCount: Int,
        stayedCount: Int,
        existingFolderCount: Int,
        proposals: [FirstRunProposal],
        stayedItems: [FirstRunStayedItem],
        isTruncated: Bool
    ) {
        self.rootURL = rootURL
        self.totalFoundCount = totalFoundCount
        self.sortableCount = sortableCount
        self.stayedCount = stayedCount
        self.existingFolderCount = existingFolderCount
        self.proposals = proposals
        self.stayedItems = stayedItems
        self.isTruncated = isTruncated
    }
}

/// Builds a FirstRunCensus from names and metadata only: a full
/// top-level scan (no 48-file sample) with offline Layer 1 rules.
/// Performs zero writes and creates zero folders.
public enum FirstRunCensusBuilder {
    public static let maximumEntries = 20_000
    public static let maximumProposals = 9
    // Files modified more recently than this are not proposed (they may
    // still be downloading). Kept short because the safety gate re-checks
    // stability and cooldown at preview/apply time regardless; a longer
    // window stranded just-downloaded files in the proposal-stage list.
    public static let recentWindow: TimeInterval = 15
    public static let mediaBucketKey = "__media__"
    public static let othersBucketKey = "__others__"

    private struct Bucket {
        var destinations: [String] = []
        var files: [(name: String, modified: Date)] = []
        var count: Int { files.count }
        var examples: [String] {
            files.sorted { ($0.modified, $0.name) > ($1.modified, $1.name) }.prefix(2).map(\.name)
        }
    }

    public static func census(
        in root: URL,
        configuration: Layer1Configuration = .default,
        now: Date = Date(),
        protectedCanonicalPaths: Set<String> = [],
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> FirstRunCensus {
        let resolvedRoot = root.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .contentModificationDateKey, .isHiddenKey,
        ]
        let allChildren = try FileManager.default.contentsOfDirectory(
            at: resolvedRoot, includingPropertiesForKeys: Array(keys), options: []
        )
        let isTruncated = allChildren.count > maximumEntries
        let children = allChildren
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .prefix(maximumEntries)

        var buckets: [String: Bucket] = [:]
        var stayed: [FirstRunStayedItem] = []
        var existingIdentities: [String: ExclusiveMover.FolderIdentity] = [:]
        var existingFolderCount = 0

        func addToBucket(key: String, destination: String, name: String, modified: Date) {
            var bucket = buckets[key] ?? Bucket()
            if !bucket.destinations.contains(destination) { bucket.destinations.append(destination) }
            bucket.files.append((name, modified))
            buckets[key] = bucket
        }

        onProgress?(0, children.count)
        for (index, child) in children.enumerated() {
            defer {
                let checked = index + 1
                if checked.isMultiple(of: 16) || checked == children.count {
                    onProgress?(checked, children.count)
                }
            }
            let name = child.lastPathComponent
            let values = try? child.resourceValues(forKeys: keys)
            let isHidden = name.hasPrefix(".") || values?.isHidden == true

            // Symlinks never move and are never treated as folders.
            if values?.isSymbolicLink == true {
                stayed.append(FirstRunStayedItem(fileName: name, reason: "Link to another file — ignored"))
                continue
            }
            // Existing subfolders are counted, never opened or moved.
            if values?.isDirectory == true {
                if !isHidden {
                    existingFolderCount += 1
                    if let identity = ExclusiveMover.folderIdentity(child) {
                        existingIdentities[name] = identity
                    }
                }
                continue
            }

            // Protected paths (Holen itself when running from Downloads).
            let canonical = resolvedRoot.appendingPathComponent(name).path
            if protectedCanonicalPaths.contains(canonical) {
                stayed.append(FirstRunStayedItem(fileName: name, reason: "Holen itself — left in Downloads"))
                continue
            }

            // Scope invariants: hidden, partials are handled below,
            // aliases, iCloud placeholders, empty and locked files.
            switch ScopeFilter.inspectCandidate(child, in: resolvedRoot) {
            case .failure(let reason):
                stayed.append(FirstRunStayedItem(
                    fileName: name,
                    reason: SweepPlanner.describeDecision(.skip(reason))
                ))
                continue
            case .success:
                break
            }
            if ScopeFilter.isPartialExtension(name) {
                stayed.append(FirstRunStayedItem(
                    fileName: name,
                    reason: SweepPlanner.describeDecision(.wait(.partialExtension))
                ))
                continue
            }
            if ScopeFilter.hasPartialSibling(for: child) {
                stayed.append(FirstRunStayedItem(
                    fileName: name,
                    reason: SweepPlanner.describeDecision(.wait(.partialSibling))
                ))
                continue
            }

            let modified = values?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified)  < recentWindow {
                stayed.append(FirstRunStayedItem(fileName: name, reason: "Still being written — left in Downloads"))
                continue
            }

            let match = Layer1Classifier.classify(fileURL: child, metadata: nil, configuration: configuration)
            let isUserRule = match.map { if case .userRule = $0.source { return true }; return false } ?? false
            let ext = child.pathExtension.lowercased()
            if !configuration.mediaFoldersEnabled,
               Layer1Configuration.mediaFileExtensions.contains(ext),
               !isUserRule {
                // Media folders off: videos/audio tidy into the confirmed
                // catch-all (Others), matching buildPlan. Unticking Others
                // in the proposal leaves them in Downloads.
                addToBucket(key: othersBucketKey, destination: "", name: name, modified: modified)
                continue
            }
            guard let match else {
                addToBucket(key: othersBucketKey, destination: "", name: name, modified: modified)
                continue
            }
            let destination = match.destinationFolder
            if !isUserRule, (destination == "Video" || destination == "Audio") {
                addToBucket(key: mediaBucketKey, destination: destination, name: name, modified: modified)
            } else {
                addToBucket(key: destination, destination: destination, name: name, modified: modified)
            }
        }

        let existingByLower: [String: String] = Dictionary(
            uniqueKeysWithValues: existingIdentities.keys.map { ($0.lowercased(), $0) }
        )
        func existingName(for candidate: String) -> String? { existingByLower[candidate.lowercased()] }

        let namedCandidates = buckets
            .filter { $0.key != othersBucketKey }
            .sorted { lhs, rhs in
                if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
                let lname = lhs.key == mediaBucketKey ? "Media" : lhs.key
                let rname = rhs.key == mediaBucketKey ? "Media" : rhs.key
                return lname.lowercased() < rname.lowercased()
            }
        let top = namedCandidates.prefix(maximumProposals)
        let overflow = namedCandidates.dropFirst(maximumProposals)
        // Categories beyond the proposal cap tidy into the Others
        // catch-all instead of stranding in the Downloads root (their
        // classifier destinations ride on the Others proposal so the
        // sort maps them there when Others is ticked). Small subject
        // categories like Invoices/Screenshots overflowed here under the
        // old five-folder cap and stayed behind.
        var overflowDestinations: [String] = []
        for (_, bucket) in overflow {
            for destination in bucket.destinations where !overflowDestinations.contains(destination) {
                overflowDestinations.append(destination)
            }
            for file in bucket.files {
                addToBucket(key: othersBucketKey, destination: "", name: file.name, modified: file.modified)
            }
        }

        var proposals: [FirstRunProposal] = []
        for (key, bucket) in top {
            let defaultName = key == mediaBucketKey ? "Media" : key
            let existing = existingName(for: defaultName)
            let destinations = key == mediaBucketKey
                ? ["Video", "Audio"].filter { bucket.destinations.contains($0) }
                : bucket.destinations
            proposals.append(FirstRunProposal(
                id: key,
                name: existing ?? defaultName,
                classifierDestinations: destinations,
                count: bucket.count,
                examples: bucket.examples,
                isOthers: false,
                isExistingFolder: existing != nil
            ))
        }
        if let others = buckets[othersBucketKey], others.count > 0 {
            let existing = existingName(for: "Others")
            proposals.append(FirstRunProposal(
                id: othersBucketKey,
                name: existing ?? "Others",
                classifierDestinations: overflowDestinations,
                count: others.count,
                examples: others.examples,
                isOthers: true,
                isExistingFolder: existing != nil
            ))
        }

        stayed.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        let sortable = proposals.reduce(0) { $0 + $1.count }
        var census = FirstRunCensus(
            rootURL: resolvedRoot,
            totalFoundCount: sortable + stayed.count,
            sortableCount: sortable,
            stayedCount: stayed.count,
            existingFolderCount: existingFolderCount,
            proposals: proposals,
            stayedItems: stayed,
            isTruncated: isTruncated
        )
        census.existingFolderIdentities = existingIdentities
        return census
    }
}
