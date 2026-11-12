import Foundation

/// A portable mapping from current IDs to immutable recording origins. A nil
/// source means the original identity cannot be proved from the saved evidence.
public struct RecordingSourceManifest: Codable, Equatable, Sendable {
    public struct AudioEntry: Codable, Equatable, Sendable {
        public let chunkID: UUID
        public let source: AudioSourceReference?
        /// Actual available extent, including a shorter extent after crash recovery.
        public let sampleCount: Int64
    }
    public struct TranscriptEntry: Codable, Equatable, Sendable {
        public let segmentID: UUID
        public let source: TranscriptSourceReference?
    }
    public let sessionID: UUID
    public let audio: [AudioEntry]
    public let segments: [TranscriptEntry]
}

public struct RecordingBookmark: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let sessionID: UUID
    public let positionMS: Int64
    public let label: String
    public let createdAt: Date
    public let sourceBookmarkID: UUID?
    public let sourceSessionID: UUID?
    public init(id: UUID = UUID(), sessionID: UUID, positionMS: Int64, label: String, createdAt: Date = Date(), sourceBookmarkID: UUID? = nil, sourceSessionID: UUID? = nil) {
        self.id = id; self.sessionID = sessionID; self.positionMS = positionMS
        self.label = label; self.createdAt = createdAt
        self.sourceBookmarkID = sourceBookmarkID; self.sourceSessionID = sourceSessionID
    }
}

/// Wall clock at a known media offset, not the time the database write finished.
public struct RecordingTimeAnchor: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let sourceSessionID: UUID
    public let runID: UUID
    public let startMS: Int64
    public let endMS: Int64?
    /// Numeric seconds preserve fractional precision with the existing ISO8601 event codec.
    public let wallClockStartUnixSeconds: Double
    public let timezone: String
    public var wallClockStart: Date { Date(timeIntervalSince1970: wallClockStartUnixSeconds) }
    public init(sessionID: UUID, sourceSessionID: UUID, runID: UUID, startMS: Int64, endMS: Int64? = nil, wallClockStart: Date, timezone: String) {
        self.sessionID = sessionID; self.sourceSessionID = sourceSessionID; self.runID = runID
        self.startMS = startMS; self.endMS = endMS
        self.wallClockStartUnixSeconds = wallClockStart.timeIntervalSince1970; self.timezone = timezone
    }
}

public struct RecordingTimeContext: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let anchors: [RecordingTimeAnchor]
    public init(sessionID: UUID, anchors: [RecordingTimeAnchor]) {
        self.sessionID = sessionID
        self.anchors = anchors.filter {
            $0.sessionID == sessionID && $0.startMS >= 0 && ($0.endMS == nil || $0.endMS! >= $0.startMS)
            && $0.wallClockStartUnixSeconds.isFinite && abs($0.wallClockStartUnixSeconds) < 253_402_300_800
        }.sorted { ($0.startMS, $0.runID.uuidString) < ($1.startMS, $1.runID.uuidString) }
    }
    private func anchor(atMS position: Int64) -> RecordingTimeAnchor? {
        guard position >= 0 else { return nil }
        // Media ranges are half-open. At a join, an unknown next source must never
        // inherit the previous source's final wall-clock instant.
        return anchors.last { $0.startMS <= position && ($0.endMS == nil || position < $0.endMS!) }
    }
    public func date(atMS position: Int64) -> Date? {
        guard let anchor = anchor(atMS: position) else { return nil }
        let seconds = anchor.wallClockStartUnixSeconds + Double(position - anchor.startMS) / 1_000
        guard seconds.isFinite, abs(seconds) < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
    public func label(atMS position: Int64) -> String {
        guard let anchor = anchor(atMS: position), let date = date(atMS: position) else { return "절대 시각 미확인" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: anchor.timezone) ?? TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
        return formatter.string(from: date)
    }
}

extension Snapshot {
    /// Replay append-only bookmark events; removing a marker never deletes its history.
    public var bookmarks: [RecordingBookmark] {
        var active: [UUID: RecordingBookmark] = [:]
        for event in events.sorted(by: { $0.sequence < $1.sequence }) {
            guard event.kind == "bookmark.added" || event.kind == "bookmark.removed",
                  let item = try? JSONCodec.decode(RecordingBookmark.self, from: Data(event.payloadJSON.utf8)),
                  item.sessionID == session.id, item.positionMS >= 0 else { continue }
            if event.kind == "bookmark.added" { active[item.id] = item }
            else { active[item.id] = nil }
        }
        return active.values.sorted { ($0.positionMS, $0.id.uuidString) < ($1.positionMS, $1.id.uuidString) }
    }
    public var timeContext: RecordingTimeContext {
        let raw = events.filter { $0.kind == "capture.clock" }.compactMap {
            try? JSONCodec.decode(RecordingTimeAnchor.self, from: Data($0.payloadJSON.utf8))
        }.filter { $0.sessionID == session.id }.sorted { $0.startMS < $1.startMS }
        // A resumed session has no current run until its first frame arrives. Do not
        // reopen an old anchor merely because the session is recording again.
        let orderedEvents = events.sorted { $0.sequence < $1.sequence }
        var previousState: CaptureState?
        var recordingEntrySequence: Int64 = 0
        for event in orderedEvents where ["session.started", "session.created", "session.state", "session.reopened"].contains(event.kind) {
            if event.kind == "session.reopened" { recordingEntrySequence = event.sequence }
            if let value = try? JSONCodec.decode(Session.self, from: Data(event.payloadJSON.utf8)) {
                if value.captureState == .recording, previousState != .recording { recordingEntrySequence = event.sequence }
                previousState = value.captureState
            }
        }
        let latestRunEvent = orderedEvents.last { $0.kind == "capture.run" }
        let latestRun = latestRunEvent.flatMap { event in
            (try? JSONDecoder().decode([String: String].self, from: Data(event.payloadJSON.utf8)))?["runID"].flatMap(UUID.init(uuidString:))
        }
        var bounded: [RecordingTimeAnchor] = []
        for (index, anchor) in raw.enumerated() {
            let nextStart = index + 1 < raw.count ? raw[index + 1].startMS : nil
            let audioEnd = audio.filter { $0.captureRunID == anchor.runID }.map { $0.sessionStartMS + $0.durationMS }.max()
            var end = anchor.endMS
            if end == nil {
                // Only the current run of an active recording may extend beyond the saved tail.
                let isCurrentRun = session.captureState == .recording && nextStart == nil
                    && latestRun == anchor.runID && (latestRunEvent?.sequence ?? 0) > recordingEntrySequence
                if !isCurrentRun {
                    guard let audioEnd else { continue }
                    end = audioEnd
                }
                if let nextStart { end = min(end ?? nextStart, nextStart) }
            }
            bounded.append(RecordingTimeAnchor(sessionID: anchor.sessionID, sourceSessionID: anchor.sourceSessionID,
                runID: anchor.runID, startMS: anchor.startMS, endMS: end, wallClockStart: anchor.wallClockStart, timezone: anchor.timezone))
        }
        return RecordingTimeContext(sessionID: session.id, anchors: bounded)
    }
}

extension Snapshot {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, session, versionID, cursor, audio, segments, gaps, events
        case recordedDurationMS, lastDurableEndMS, generatedAt
    }
    private enum AnnotationKeys: String, CodingKey { case bookmarks, timeContext }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion); try c.encode(session, forKey: .session)
        try c.encode(versionID, forKey: .versionID); try c.encode(cursor, forKey: .cursor)
        try c.encode(audio, forKey: .audio); try c.encode(segments, forKey: .segments)
        try c.encode(gaps, forKey: .gaps); try c.encode(events, forKey: .events)
        try c.encode(recordedDurationMS, forKey: .recordedDurationMS)
        try c.encode(lastDurableEndMS, forKey: .lastDurableEndMS); try c.encode(generatedAt, forKey: .generatedAt)
        var extra = encoder.container(keyedBy: AnnotationKeys.self)
        try extra.encode(bookmarks, forKey: .bookmarks); try extra.encode(timeContext, forKey: .timeContext)
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        session = try c.decode(Session.self, forKey: .session)
        versionID = try c.decode(String.self, forKey: .versionID)
        cursor = try c.decode(ChangeCursor.self, forKey: .cursor)
        audio = try c.decode([AudioChunk].self, forKey: .audio)
        segments = try c.decode([TranscriptSegment].self, forKey: .segments)
        gaps = try c.decode([Gap].self, forKey: .gaps)
        events = try c.decode([ChangeEvent].self, forKey: .events)
        recordedDurationMS = try c.decode(Int64.self, forKey: .recordedDurationMS)
        lastDurableEndMS = try c.decode(Int64.self, forKey: .lastDurableEndMS)
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        // Derived annotation keys are a convenience for consumers. Events remain authoritative,
        // and snapshots written before these extra keys existed continue to decode unchanged.
    }
}
