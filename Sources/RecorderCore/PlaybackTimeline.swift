import Foundation

/// Session time is retained even though playback jumps over intervals without audio.
public struct PlaybackTimeline: Sendable {
    public struct Clip: Equatable, Sendable {
        public let chunk: AudioChunk
        public let startMS: Int64
        public let endMS: Int64
    }
    public struct Location: Equatable, Sendable {
        public let clipIndex: Int
        public let sessionMS: Int64
        public let offsetMS: Int64
        public let skippedRange: Range<Int64>?
        public let skippedKind: GapKind?
    }
    public enum GapKind: String, Sendable { case pause, missing }
    public let clips: [Clip]
    public let gaps: [Gap]
    public let durationMS: Int64
    public let excludedChunkCount: Int

    public init(snapshot: Snapshot) {
        gaps = snapshot.gaps.filter { $0.sessionID == snapshot.session.id }
        var accepted: [Clip] = []
        var boundary = max(0, snapshot.lastDurableEndMS, snapshot.bookmarks.map(\.positionMS).max() ?? 0)
        for gap in gaps { boundary = max(boundary, gap.endMS ?? gap.startMS) }
        for segment in snapshot.segments where segment.sessionID == snapshot.session.id && segment.state != .retracted {
            if segment.startMS >= 0, segment.endMS >= segment.startMS { boundary = max(boundary, segment.endMS) }
        }
        for chunk in snapshot.audio.sorted(by: {
            $0.sessionStartMS == $1.sessionStartMS ? $0.id.uuidString < $1.id.uuidString : $0.sessionStartMS < $1.sessionStartMS
        }) {
            guard chunk.sessionID == snapshot.session.id, chunk.sessionStartMS >= 0,
                  chunk.sampleStart >= 0, chunk.sampleCount > 0,
                  (8_000...192_000).contains(chunk.sampleRate), (1...8).contains(chunk.channels),
                  chunk.sampleCount <= Int64.max / 1_000 else { continue }
            let duration = chunk.sampleCount * 1_000 / Int64(chunk.sampleRate)
            guard duration > 0, chunk.sessionStartMS <= Int64.max - duration else { continue }
            let end = chunk.sessionStartMS + duration
            boundary = max(boundary, end)
            guard chunk.integrity == "verified", chunk.trackID == "microphone",
                  chunk.sessionStartMS >= (accepted.last?.endMS ?? 0) else { continue }
            accepted.append(Clip(chunk: chunk, startMS: chunk.sessionStartMS, endMS: end))
        }
        clips = accepted
        excludedChunkCount = snapshot.audio.count - accepted.count
        durationMS = boundary
    }

    /// Exact clip ends select the next clip. At the session end there is no playable location.
    public func location(atMS requestedMS: Int64) -> Location? {
        let target = min(max(0, requestedMS), durationMS)
        guard let index = clips.firstIndex(where: { $0.endMS > target }) else { return nil }
        let clip = clips[index]
        let position = max(target, clip.startMS)
        let skipped = position > target ? target..<position : nil
        return Location(clipIndex: index, sessionMS: position, offsetMS: position - clip.startMS,
                        skippedRange: skipped, skippedKind: skipped.map { gapKind(in: $0) })
    }

    /// A skipped range is deliberate only when known pause records cover the entire interval.
    public func gapKind(in range: Range<Int64>) -> GapKind {
        var covered = range.lowerBound
        for gap in gaps.filter({ $0.kind == "pause" && $0.certainty == "known" }).sorted(by: { $0.startMS < $1.startMS }) {
            guard gap.startMS <= covered else { break }
            covered = max(covered, gap.endMS ?? covered)
            if covered >= range.upperBound { return .pause }
        }
        return .missing
    }
}
