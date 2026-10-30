import Foundation

/// IDM-style dynamic segmentation. A free connection first takes an idle unfinished segment.
/// If none is left, it splits the busy segment with the most bytes left and takes the back half.
public enum SegmentPlanner {
    public static let minimumSplit: Int64 = 512 * 1024

    public enum Assignment: Equatable {
        case resume(index: Int)
        case split(victim: Int, newSegment: Segment)
    }

    public static func nextAssignment(segments: [Segment], busy: Set<Int>, minimumSplit: Int64 = minimumSplit) -> Assignment? {
        if let idle = segments.indices.first(where: { !busy.contains($0) && !segments[$0].isDone }) {
            return .resume(index: idle)
        }
        let candidates = busy.filter { segments[$0].end != .max && segments[$0].remaining >= 2 * minimumSplit }
        guard let victim = candidates.max(by: { segments[$0].remaining < segments[$1].remaining }) else { return nil }
        let segment = segments[victim]
        let mid = segment.next + segment.remaining / 2
        return .split(victim: victim, newSegment: Segment(start: mid, end: segment.end))
    }

    /// Applies an assignment and returns the index of the segment the free connection should fetch.
    public static func apply(_ assignment: Assignment, to segments: inout [Segment]) -> Int {
        switch assignment {
        case .resume(let index):
            return index
        case .split(let victim, let newSegment):
            segments[victim].end = newSegment.start - 1
            segments.append(newSegment)
            return segments.count - 1
        }
    }
}
