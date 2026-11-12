import Foundation

/// A display-only projection. Stored session offsets, sample positions and wall-clock anchors
/// remain unchanged; seek requests are translated back to the stored session coordinate.
public struct ElapsedTimeline: Equatable, Sendable {
    public enum Policy: Equatable, Sendable {
        /// Existing session-coordinate behavior, including intentional waiting intervals.
        case includingPauses
        /// Collapse only explicitly known pauses. Missing, damaged and uncertain time remains visible.
        case excludingKnownPauses
    }

    public let policy: Policy
    public let rawDurationMS: Int64
    public let durationMS: Int64
    /// Disjoint half-open ranges collapsed from the raw session coordinate.
    public let excludedRanges: [Range<Int64>]

    /// observedEndMS extends the immutable snapshot for a live recorder clock and bounds open
    /// pauses. The caller freezes its live clock on pause or rebuilds with a new observed boundary.
    public init(snapshot: Snapshot, observedEndMS: Int64? = nil, policy: Policy = .includingPauses) {
        self.policy = policy
        let playback = PlaybackTimeline(snapshot: snapshot)
        let boundary = max(0, playback.durationMS, observedEndMS ?? 0)
        rawDurationMS = boundary
        guard policy == .excludingKnownPauses else {
            excludedRanges = []
            durationMS = boundary
            return
        }

        func clipped(_ start: Int64, _ end: Int64?) -> Range<Int64>? {
            guard start >= 0 else { return nil }
            let upper = min(boundary, end ?? boundary)
            guard start < upper else { return nil }
            return start..<upper
        }

        let ownGaps = snapshot.gaps.filter { $0.sessionID == snapshot.session.id }
        let pauses = Self.union(ownGaps.filter { $0.kind == "pause" && $0.certainty == "known" }
            .compactMap { clipped($0.startMS, $0.endMS) })

        // A malformed/contradictory pause record must not hide actual audio or a missing-audio
        // warning. Even a damaged chunk's valid time range stays protected for correction.
        var protected = ownGaps.filter { $0.kind != "pause" || $0.certainty != "known" }
            .compactMap { clipped($0.startMS, $0.endMS) }
        for chunk in snapshot.audio where chunk.sessionID == snapshot.session.id {
            guard chunk.sessionStartMS >= 0, chunk.sampleCount > 0,
                  (8_000...192_000).contains(chunk.sampleRate), (1...8).contains(chunk.channels),
                  chunk.sampleCount <= Int64.max / 1_000 else { continue }
            let duration = chunk.sampleCount * 1_000 / Int64(chunk.sampleRate)
            guard duration > 0, chunk.sessionStartMS <= Int64.max - duration,
                  let range = clipped(chunk.sessionStartMS, chunk.sessionStartMS + duration) else { continue }
            protected.append(range)
        }
        let keep = Self.union(protected)
        var excluded: [Range<Int64>] = []
        var keepIndex = 0
        for pause in pauses {
            var cursor = pause.lowerBound
            while keepIndex < keep.count && keep[keepIndex].upperBound <= cursor { keepIndex += 1 }
            var index = keepIndex
            while index < keep.count && keep[index].lowerBound < pause.upperBound {
                let occupied = keep[index]
                if cursor < occupied.lowerBound { excluded.append(cursor..<min(occupied.lowerBound, pause.upperBound)) }
                cursor = max(cursor, occupied.upperBound)
                if cursor >= pause.upperBound { break }
                index += 1
            }
            if cursor < pause.upperBound { excluded.append(cursor..<pause.upperBound) }
        }
        excludedRanges = excluded
        // Disjoint ranges within 0...boundary cannot sum beyond Int64.max.
        durationMS = boundary - excluded.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    /// Several raw positions inside a pause share the same displayed position. The upper end
    /// is not clamped: a cached projection can translate a still-growing live capture clock.
    public func elapsedMS(atSessionMS requested: Int64) -> Int64 {
        let target = max(0, requested)
        var removed: Int64 = 0
        for range in excludedRanges {
            if target <= range.lowerBound { break }
            removed += min(target, range.upperBound) - range.lowerBound
        }
        return target - removed
    }

    /// At a collapsed pause boundary, prefer the position after the pause. PlaybackTimeline
    /// can then resolve a playable successor or report that no audio exists at the end.
    /// The caller bounds playback requests. Arithmetic beyond Int64.max saturates safely.
    public func sessionMS(atElapsedMS requested: Int64) -> Int64 {
        let target = max(0, requested)
        var removed: Int64 = 0
        for range in excludedRanges {
            let collapsed = range.lowerBound - removed
            if target < collapsed { break }
            removed += range.upperBound - range.lowerBound
        }
        let sum = target.addingReportingOverflow(removed)
        return sum.overflow ? Int64.max : sum.partialValue
    }

    private static func union(_ ranges: [Range<Int64>]) -> [Range<Int64>] {
        let sorted = ranges.sorted {
            ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound)
        }
        var result: [Range<Int64>] = []
        for range in sorted {
            if let previous = result.last, range.lowerBound <= previous.upperBound {
                result[result.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
            } else { result.append(range) }
        }
        return result
    }
}
