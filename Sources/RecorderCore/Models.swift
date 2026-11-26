import Foundation

public enum RecorderError: Error, CustomStringConvertible {
    case invalid(String), database(String), conflict(String), missing(String)
    public var description: String {
        switch self {
        case .invalid(let s): return "Invalid input: \(s)"
        case .database(let s): return "Storage failure: \(s)"
        case .conflict(let s): return "Conflict: \(s)"
        case .missing(let s): return "Not found: \(s)"
        }
    }
}

public enum CaptureState: String, Codable, Sendable { case recording, paused, interrupted, ended }
public enum TranscriptState: String, Codable, Sendable { case partial, final, retracted }
public enum FaultPoint: String, CaseIterable, Sendable {
    case afterIntent, afterPartialWrite, beforeRename, afterRename, beforeDatabaseCommit, afterDatabaseCommit
}

public struct Session: Codable, Equatable, Sendable {
    public let id: UUID
    public let companyID: String
    public let projectID: String
    public var title: String
    public let kind: String
    public let round: Int
    public let startedAt: Date
    public let timezone: String
    /// Legacy acknowledgement, retained only when reading an older saved record.
    public let noticeAcknowledgedAt: Date?
    public let generation: UUID
    public var captureState: CaptureState
    public var endedAt: Date?
    public var transcriptionState: String
    public var centralState: String
    /// Soft deletion keeps media and the complete event history recoverable.
    public var trashedAt: Date?
    /// Ordered source records for a newly merged record.
    public var sourceSessionIDs: [UUID]?
    /// Original capture preference. Older records have no preference and resume in WAV.
    public let recordingFileFormat: RecordingFileFormat?
    public var isTrashed: Bool { trashedAt != nil }
    public init(title: String, companyID: String = "unclassified", projectID: String = "unclassified", kind: String = "consultation", round: Int = 1, recordingFileFormat: RecordingFileFormat? = nil) {
        self.id = UUID(); self.companyID = companyID; self.projectID = projectID
        self.title = title; self.kind = kind; self.round = round
        self.startedAt = Date(); self.timezone = "Asia/Seoul"; self.noticeAcknowledgedAt = nil
        self.generation = UUID(); self.captureState = .recording
        self.transcriptionState = "not_started"; self.centralState = "not_connected"
        self.recordingFileFormat = recordingFileFormat
    }
}

/// Immutable identity and position in the original capture. Current chunk IDs and
/// sessionStartMS may change when records are combined; these coordinates do not.
public struct AudioSourceReference: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let captureRunID: UUID
    public let chunkID: UUID
    public let sessionStartMS: Int64
    public let sampleStart: Int64
    public let sampleRate: Int
    /// The time of the first sample, never the time the file was saved or combined.
    public let recordedAtUnixSeconds: Double?
    public init(sessionID: UUID, captureRunID: UUID, chunkID: UUID, sessionStartMS: Int64,
                sampleStart: Int64, sampleRate: Int, recordedAt: Date? = nil) {
        self.sessionID = sessionID; self.captureRunID = captureRunID; self.chunkID = chunkID
        self.sessionStartMS = sessionStartMS; self.sampleStart = sampleStart; self.sampleRate = sampleRate
        self.recordedAtUnixSeconds = recordedAt?.timeIntervalSince1970
    }
}

/// The original transcript revision and its original recording coordinates.
public struct TranscriptSourceReference: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let sourceRunID: UUID
    public let segmentID: UUID
    public let revision: Int
    public let startMS: Int64
    public let endMS: Int64
    public let recordedAtUnixSeconds: Double?
    public init(sessionID: UUID, sourceRunID: UUID, segmentID: UUID, revision: Int,
                startMS: Int64, endMS: Int64, recordedAt: Date? = nil) {
        self.sessionID = sessionID; self.sourceRunID = sourceRunID; self.segmentID = segmentID
        self.revision = revision; self.startMS = startMS; self.endMS = endMS
        self.recordedAtUnixSeconds = recordedAt?.timeIntervalSince1970
    }
}

public struct AudioChunk: Codable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let captureRunID: UUID
    public let trackID: String
    public let sampleStart: Int64
    public let sampleCount: Int64
    public let sampleRate: Int
    public let channels: Int
    public let sessionStartMS: Int64
    public let relativePath: String
    public let sha256: String
    public let byteCount: Int
    public let durableAt: Date
    public var integrity: String
    /// Absent in older data when provenance has not been established.
    public var source: AudioSourceReference? = nil
    public var durationMS: Int64 { sampleCount * 1_000 / Int64(sampleRate) }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let sourceRunID: UUID
    public let revision: Int
    public let orderKey: Int64
    public let startMS: Int64
    public let endMS: Int64
    public let text: String
    public let state: TranscriptState
    public let speaker: String
    public let replaces: [UUID]
    public let source: TranscriptSourceReference?
    public init(id: UUID, sessionID: UUID, sourceRunID: UUID, revision: Int, orderKey: Int64, startMS: Int64, endMS: Int64, text: String, state: TranscriptState, replaces: [UUID] = [], speaker: String = "unknown", source: TranscriptSourceReference? = nil) {
        self.id = id; self.sessionID = sessionID; self.sourceRunID = sourceRunID
        self.revision = revision; self.orderKey = orderKey; self.startMS = startMS; self.endMS = endMS
        self.text = text; self.state = state; self.speaker = speaker; self.replaces = replaces; self.source = source
    }
    func withSource(_ source: TranscriptSourceReference?) -> TranscriptSegment {
        TranscriptSegment(id: id, sessionID: sessionID, sourceRunID: sourceRunID, revision: revision,
            orderKey: orderKey, startMS: startMS, endMS: endMS, text: text, state: state,
            replaces: replaces, speaker: speaker, source: source)
    }
}

public struct Gap: Codable, Equatable, Sendable {
    public let id: String
    public let sessionID: UUID
    public let startMS: Int64
    public let endMS: Int64?
    public let kind: String
    public let reason: String
    public let certainty: String
}

public struct ChangeEvent: Codable, Equatable, Sendable {
    public let eventID: UUID
    public let sessionID: UUID
    public let sequence: Int64
    public let kind: String
    public let entityID: String
    public let revision: Int
    /// JSON data as text; consumer must parse as data, never execute transcript content.
    public let payloadJSON: String
    public let recordedAt: Date
}
public struct ChangeCursor: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let generation: UUID
    public let sequence: Int64
    public init(sessionID: UUID, generation: UUID, sequence: Int64) {
        self.sessionID = sessionID; self.generation = generation; self.sequence = sequence
    }
}
public struct ChangePage: Codable, Sendable {
    public let events: [ChangeEvent]
    public let cursor: ChangeCursor
    public let hasMore: Bool
}
public struct Snapshot: Codable, Sendable {
    public let schemaVersion: Int
    public let session: Session
    public let versionID: String
    public let cursor: ChangeCursor
    public let audio: [AudioChunk]
    public let segments: [TranscriptSegment]
    public let gaps: [Gap]
    public let events: [ChangeEvent]
    public let recordedDurationMS: Int64
    public let lastDurableEndMS: Int64
    public let generatedAt: Date
    /// Includes stopped intervals, damaged audio, and current transcript tails so continuation never rewinds time.
    public var lastCaptureBoundaryMS: Int64 {
        let mediaBoundary = max(audio.map { $0.sessionStartMS + $0.durationMS }.max() ?? 0,
                                gaps.map { $0.endMS ?? $0.startMS }.max() ?? 0)
        let transcriptBoundary = segments.filter { $0.state != .retracted && $0.startMS >= 0 && $0.endMS >= $0.startMS }.map(\.endMS).max() ?? 0
        return max(mediaBoundary, transcriptBoundary, bookmarks.map(\.positionMS).max() ?? 0)
    }
}
public struct RecoveryReport: Codable, Sendable {
    public var importedChunks = 0
    public var salvagedChunks = 0
    public var damagedChunks = 0
    public var interruptedSessions = 0
    public var issues: [String] = []
    public init() {}
    public var hasFindings: Bool {
        importedChunks > 0 || salvagedChunks > 0 || damagedChunks > 0 || interruptedSessions > 0 || !issues.isEmpty
    }
}

public enum JSONCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
    static func string<T: Encodable>(_ value: T) throws -> String { String(decoding: try encode(value), as: UTF8.self) }
}
