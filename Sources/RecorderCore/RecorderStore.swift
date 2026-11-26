import Foundation
import Darwin

private struct PreparedOpusCapture: Codable {
    let opus: AudioChunk
    let wav: AudioChunk
}

/// Single local writer. The process lock prevents recovery from interrupting a live recording.
/// This store does not access the microphone, network, or inference engines.
public final class RecorderStore: @unchecked Sendable {
    public let root: URL
    private let db: Database
    private let lock = NSRecursiveLock()
    private let processLock: Int32
    public init(root: URL) throws {
        self.root = root.standardizedFileURL
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(self.root.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw RecorderError.database("Cannot open writer lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw RecorderError.conflict("Another writer owns this recording directory") }
        do {
            self.db = try Database(url: self.root.appendingPathComponent("recorder.sqlite"))
            self.processLock = fd
        } catch { close(fd); throw error }
    }
    deinit { flock(processLock, LOCK_UN); close(processLock) }
    func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    private func decode<T: Decodable>(_ type: T.Type, _ value: String) throws -> T { try JSONCodec.decode(type, from: Data(value.utf8)) }
    private func lastEventSequence(_ id: UUID) throws -> Int64 {
        Int64(try db.rows("SELECT COALESCE(MAX(seq),0) FROM events WHERE session_id=?", [id.uuidString])[0][0])!
    }
    private func event(sessionID: UUID, kind: String, entityID: String, revision: Int = 1, payload: String) throws {
        let next = try lastEventSequence(sessionID) + 1
        let value = ChangeEvent(eventID: UUID(), sessionID: sessionID, sequence: next, kind: kind, entityID: entityID, revision: revision, payloadJSON: payload, recordedAt: Date())
        try db.execute("INSERT INTO events(session_id,seq,event_id,payload) VALUES(?,?,?,?)", [sessionID.uuidString, String(next), value.eventID.uuidString, try JSONCodec.string(value)])
        try db.execute("INSERT INTO outbox(event_id) VALUES(?)", [value.eventID.uuidString])
    }
    public func createSession(title: String, companyID: String = "unclassified", projectID: String = "unclassified",
                              recordingFileFormat: RecordingFileFormat? = nil) throws -> Session {
        try locked {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !companyID.isEmpty, !projectID.isEmpty else { throw RecorderError.invalid("Session metadata") }
            let sessions = try listSessions()
            guard !sessions.contains(where: { $0.captureState == .recording || $0.captureState == .paused }) else { throw RecorderError.conflict("Finish or recover the active session first") }
            let session = Session(title: title, companyID: companyID, projectID: projectID, recordingFileFormat: recordingFileFormat)
            try FileManager.default.createDirectory(at: audioDirectory(session.id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try db.transaction {
                let payload = try JSONCodec.string(session)
                try db.execute("INSERT INTO sessions(id,payload) VALUES(?,?)", [session.id.uuidString,payload])
                try event(sessionID: session.id, kind: "session.started", entityID: session.id.uuidString, payload: payload)
            }
            return session
        }
    }
    public func listSessions(includeTrashed: Bool = false) throws -> [Session] {
        try locked { try db.rows("SELECT payload FROM sessions ORDER BY rowid").map { try decode(Session.self, $0[0]) }.filter { includeTrashed || !$0.isTrashed } }
    }
    /// Library durations use saved, verified audio only; pauses and transcript tails do not add time.
    /// Read IDs and chunk metadata in batches without loading transcript/event histories or audio bytes.
    public func recordedDurations() throws -> [UUID: Int64] {
        try locked {
            var durations: [UUID: Int64] = [:]
            for row in try db.rows("SELECT id FROM sessions") {
                guard let id = UUID(uuidString: row[0]) else { throw RecorderError.invalid("Session identity") }
                durations[id] = 0
            }
            for row in try db.rows("SELECT payload FROM chunks") {
                let chunk = try decode(AudioChunk.self, row[0])
                try validateChunkMetadata(chunk)
                guard let duration = durations[chunk.sessionID] else { throw RecorderError.invalid("Audio session identity") }
                if chunk.integrity == "verified" {
                    durations[chunk.sessionID] = try addingTime(duration, chunk.durationMS)
                }
            }
            return durations
        }
    }

    public func compressedAudioSessionIDs() throws -> Set<UUID> {
        Set(try recordingAudioFormats().compactMap { $0.value == .wav ? nil : $0.key })
    }

    /// Read format metadata without opening audio files or loading session snapshots.
    public func recordingAudioFormats(sessionID: UUID? = nil) throws -> [UUID: RecordingAudioFormat] {
        try locked {
            let sessionFilter = sessionID == nil ? "" : " AND session_id = ?"
            let rows = try db.rows("""
                SELECT DISTINCT session_id, substr(json_extract(payload, '$.relativePath'), -3)
                FROM chunks
                WHERE json_extract(payload, '$.integrity') = 'verified'
                  AND json_extract(payload, '$.relativePath') IN (
                    'sessions/' || session_id || '/audio/' || id || '.wav',
                    'sessions/' || session_id || '/audio/' || id || '.caf'
                  )\(sessionFilter)
                """, sessionID.map { [$0.uuidString] } ?? [])
            return try rows.reduce(into: [:]) { formats, row in
                guard let id = UUID(uuidString: row[0]) else { throw RecorderError.invalid("Audio session identity") }
                let format: RecordingAudioFormat = row[1] == "wav" ? .wav : .opus
                formats[id] = formats[id]?.combining(format) ?? format
            }
        }
    }

    public func recordedDuration(for id: UUID) throws -> Int64 {
        try locked {
            try allChunks(id).reduce(into: Int64(0)) { duration, chunk in
                try validateChunkMetadata(chunk)
                if chunk.integrity == "verified" { duration = try addingTime(duration, chunk.durationMS) }
            }
        }
    }

    public func session(_ id: UUID) throws -> Session {
        try locked {
            guard let row = try db.rows("SELECT payload FROM sessions WHERE id=?", [id.uuidString]).first else { throw RecorderError.missing("Session") }
            return try decode(Session.self, row[0])
        }
    }
    private func saveSession(_ session: Session) throws {
        let payload = try JSONCodec.string(session)
        try db.execute("UPDATE sessions SET payload=? WHERE id=?", [payload, session.id.uuidString])
        try event(sessionID: session.id, kind: "session.state", entityID: session.id.uuidString, payload: payload)
    }
    public func transition(_ id: UUID, to state: CaptureState, atMS: Int64) throws {
        try locked {
            var session = try session(id)
            guard !session.isTrashed else { throw RecorderError.invalid("휴지통에서 복원한 뒤 상태를 변경해 주세요.") }
            let allowed: [CaptureState: Set<CaptureState>] = [.recording: [.paused,.ended,.interrupted], .paused: [.recording,.ended,.interrupted], .interrupted: [.recording,.ended], .ended: []]
            guard allowed[session.captureState]?.contains(state) == true, atMS >= 0 else { throw RecorderError.invalid("Capture transition") }
            let start = try lastAudioEnd(id)
            guard atMS >= start else { throw RecorderError.invalid("Transition predates saved audio") }
            try db.transaction {
                if session.captureState == .recording { try recordUncoveredGap(sessionID: id, from: start, to: atMS) }
                if session.captureState == .paused || session.captureState == .interrupted {
                    let gaps = try allGaps(id).filter { $0.endMS == nil }
                    for gap in gaps where gap.kind == "pause" || gap.kind == "interruption" {
                        guard atMS >= gap.startMS else { throw RecorderError.invalid("Transition predates open gap") }
                        let closed = Gap(id: gap.id, sessionID: id, startMS: gap.startMS, endMS: atMS, kind: gap.kind, reason: gap.reason, certainty: gap.certainty)
                        try setGap(closed)
                    }
                }
                if state == .paused || state == .interrupted {
                    try setGap(Gap(id: UUID().uuidString, sessionID: id, startMS: atMS, endMS: nil, kind: state == .paused ? "pause" : "interruption", reason: state == .paused ? "user_pause" : "capture_stopped", certainty: "known"))
                }
                session.captureState = state
                if state == .ended { session.endedAt = Date() }
                try saveSession(session)
            }
        }
    }
    /// Explicit continuation of a finished record. Keeps the old end event and all media intact.
    public func reopenSession(_ id: UUID, atMS: Int64) throws {
        try locked {
            var session = try session(id)
            guard !session.isTrashed else { throw RecorderError.invalid("휴지통에서 복원한 뒤 이어 녹음해 주세요.") }
            guard session.captureState == .ended else { throw RecorderError.invalid("Only an ended session can be reopened") }
            guard !(try listSessions()).contains(where: { $0.captureState == .recording || $0.captureState == .paused }) else {
                throw RecorderError.conflict("Finish the active session first")
            }
            let mediaBoundary = max(try lastAudioEnd(id), try allGaps(id).map { $0.endMS ?? $0.startMS }.max() ?? 0)
            let transcriptBoundary = try visibleSegments(id).filter { $0.startMS >= 0 && $0.endMS >= $0.startMS }.map(\.endMS).max() ?? 0
            let bookmarkBoundary = try bookmarks(sessionID: id).map(\.positionMS).max() ?? 0
            let boundary = max(mediaBoundary, transcriptBoundary, bookmarkBoundary)
            guard atMS >= boundary else { throw RecorderError.invalid("Continuation predates the previous ending") }
            try db.transaction {
                // The payload retains the prior endedAt; recordedAt records the explicit continuation.
                try event(sessionID: id, kind: "session.reopened", entityID: id.uuidString, payload: JSONCodec.string(session))
                if atMS > boundary {
                    try setGap(Gap(id: UUID().uuidString, sessionID: id, startMS: boundary, endMS: atMS,
                                   kind: "pause", reason: "user_resume_after_end", certainty: "known"))
                }
                session.captureState = .recording; session.endedAt = nil
                try saveSession(session)
            }
        }
    }
    private func audioDirectory(_ id: UUID) -> URL { root.appendingPathComponent("sessions/\(id.uuidString)/audio", isDirectory: true) }
    private func allChunks(_ id: UUID) throws -> [AudioChunk] {
        try db.rows("SELECT payload FROM chunks WHERE session_id=?", [id.uuidString]).map { try decode(AudioChunk.self, $0[0]) }.sorted { ($0.sessionStartMS,$0.sampleStart) < ($1.sessionStartMS,$1.sampleStart) }
    }
    private func lastAudioEnd(_ id: UUID) throws -> Int64 { try allChunks(id).map { $0.sessionStartMS + $0.durationMS }.max() ?? 0 }
    private func allGaps(_ id: UUID) throws -> [Gap] { try db.rows("SELECT payload FROM gaps WHERE session_id=? ORDER BY rowid", [id.uuidString]).map { try decode(Gap.self, $0[0]) } }
    private func setGap(_ gap: Gap) throws {
        let payload = try JSONCodec.string(gap)
        if try db.rows("SELECT payload FROM gaps WHERE id=?", [gap.id]).first?.first == payload { return }
        try db.execute("INSERT INTO gaps(id,session_id,payload) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", [gap.id,gap.sessionID.uuidString,payload])
        try event(sessionID: gap.sessionID, kind: "gap.upsert", entityID: gap.id, payload: payload)
    }
    public func appendAudio(sessionID: UUID, captureRunID: UUID, sampleStart: Int64, sessionStartMS: Int64,
                            samples: [Int16], sampleRate: Int = 16_000, channels: Int = 1, recordedAt: Date? = nil,
                            format: RecordingFileFormat = .wav, fault: ((FaultPoint) throws -> Void)? = nil) throws -> AudioChunk {
        try locked {
            let recordingSession = try session(sessionID)
            guard !recordingSession.isTrashed, recordingSession.captureState == .recording else { throw RecorderError.invalid("Session is not recording") }
            guard sampleStart >= 0, sessionStartMS >= 0, validRecordingDate(recordedAt?.timeIntervalSince1970) else { throw RecorderError.invalid("Negative sample/time position or invalid recording date") }
            let data = try WaveFile.encode(samples: samples, sampleRate: sampleRate, channels: channels)
            let id = UUID()
            let wav = AudioChunk(id: id, sessionID: sessionID, captureRunID: captureRunID, trackID: "microphone", sampleStart: sampleStart, sampleCount: Int64(samples.count / channels), sampleRate: sampleRate, channels: channels, sessionStartMS: sessionStartMS, relativePath: AudioStorageFormat.wav.path(sessionID: sessionID, chunkID: id), sha256: WaveFile.sha256(data), byteCount: data.count, durableAt: Date(), integrity: "verified",
                source: AudioSourceReference(sessionID: sessionID, captureRunID: captureRunID, chunkID: id,
                    sessionStartMS: sessionStartMS, sampleStart: sampleStart, sampleRate: sampleRate, recordedAt: recordedAt))
            // The store lock covers validation through commit. Reuse this one read
            // instead of decoding the entire recording four times per new chunk.
            let existingChunks = try allChunks(sessionID)
            try validatePlacement(wav, existingChunks: existingChunks)
            let previousEnd = existingChunks.map { $0.sessionStartMS + $0.durationMS }.max() ?? 0
            guard sessionStartMS >= previousEnd else { throw RecorderError.invalid("Capture time cannot move backwards") }
            let runChunks = existingChunks.filter { $0.captureRunID == captureRunID }.sorted { $0.sampleStart < $1.sampleStart }
            if let previous = runChunks.last, let first = runChunks.first {
                guard sampleStart == previous.sampleStart + previous.sampleCount,
                      sessionStartMS == first.sessionStartMS + sampleStart * 1_000 / Int64(sampleRate) else {
                    throw RecorderError.invalid("Non-contiguous capture run; record an interruption and start a new run")
                }
            } else if sampleStart != 0 { throw RecorderError.invalid("A capture run starts at sample zero") }
            let wavURL = root.appendingPathComponent(wav.relativePath)
            let intent = wavURL.deletingPathExtension().appendingPathExtension("chunk.json")
            let wavPartial = wavURL.appendingPathExtension("partial")
            try DurableFile.atomic(try JSONCodec.encode(wav), to: intent)
            try fault?(.afterIntent)
            try DurableFile.write(data, to: wavPartial)
            try fault?(.afterPartialWrite)
            var chunk = wav
            var staged = wavPartial
            if format == .opus {
                // Keep this WAV recoverable while preparing and verifying the compressed file.
                try DurableFile.syncDirectory(wavURL.deletingLastPathComponent())
                let opusStaging = wavURL.deletingPathExtension().appendingPathExtension("pending.caf")
                let pcm = WaveFile.PCM(samples: samples, sampleRate: sampleRate, channels: channels, truncated: false)
                if let opus = try prepareLiveOpus(pcm, basedOn: wav, at: opusStaging) {
                    try DurableFile.atomic(try JSONCodec.encode(PreparedOpusCapture(opus: opus, wav: wav)), to: intent)
                    chunk = opus
                    staged = opusStaging
                }
            }
            let final = root.appendingPathComponent(chunk.relativePath)
            try fault?(.beforeRename)
            try FileManager.default.moveItem(at: staged, to: final)
            try DurableFile.syncDirectory(final.deletingLastPathComponent())
            try fault?(.afterRename)
            try db.transaction {
                try recordUncoveredGap(sessionID: sessionID, from: previousEnd, to: sessionStartMS)
                try insertChunk(chunk, placementValidated: true)
                try fault?(.beforeDatabaseCommit)
            }
            try fault?(.afterDatabaseCommit)
            if chunk.storageFormat == .caf { try? FileManager.default.removeItem(at: wavPartial) }
            return chunk
        }
    }

    private func prepareLiveOpus(_ pcm: WaveFile.PCM, basedOn wav: AudioChunk, at url: URL) throws -> AudioChunk? {
        do {
            try OpusCAF.encode(pcm, to: url)
        } catch RecorderError.invalid {
            try removeStagedAudioIfPresent(url)
            return nil
        }
        try syncOpusFile(url)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let opus = wav.replacingFile(with: .caf, data: data)
        do {
            try OpusCAF.validate(url, chunk: opus)
        } catch {
            try removeStagedAudioIfPresent(url)
            return nil
        }
        return opus
    }

    private func removeStagedAudioIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
    }
    private func recordUncoveredGap(sessionID: UUID, from start: Int64, to end: Int64) throws {
        guard end > start else { return }
        var position = start
        let gaps = try allGaps(sessionID).filter { $0.endMS != nil }.sorted { $0.startMS < $1.startMS }
        func missing(_ lower: Int64, _ upper: Int64) throws {
            guard upper > lower else { return }
            try setGap(Gap(id: "uncovered:\(sessionID):\(lower):\(upper)", sessionID: sessionID, startMS: lower, endMS: upper, kind: "audio_missing", reason: "uncovered_capture_interval", certainty: "known"))
        }
        for gap in gaps where gap.startMS < end && gap.endMS! > position {
            try missing(position, min(gap.startMS, end))
            position = max(position, gap.endMS!)
        }
        try missing(position, end)
    }
    private func validRecordingDate(_ seconds: Double?) -> Bool {
        seconds == nil || (seconds!.isFinite && abs(seconds!) < 253_402_300_800)
    }
    private func validateChunkMetadata(_ chunk: AudioChunk) throws {
        guard chunk.sampleCount > 0, chunk.sampleStart >= 0, chunk.sessionStartMS >= 0,
              (8_000...192_000).contains(chunk.sampleRate), (1...8).contains(chunk.channels), chunk.trackID == "microphone",
              chunk.hasCanonicalAudioPath, chunk.byteCount >= 44,
              chunk.sampleCount <= Int64(Int32.max), chunk.sampleStart <= Int64.max - chunk.sampleCount,
              chunk.sessionStartMS <= Int64.max - chunk.durationMS else { throw RecorderError.invalid("Chunk metadata/path") }
        if let source = chunk.source {
            guard source.sessionStartMS >= 0, source.sampleStart >= 0, source.sampleRate == chunk.sampleRate,
                  source.sampleStart <= Int64.max - chunk.sampleCount,
                  source.sessionStartMS <= Int64.max - chunk.durationMS,
                  validRecordingDate(source.recordedAtUnixSeconds) else { throw RecorderError.invalid("Audio source reference") }
        }
    }
    private func validatePlacement(_ chunk: AudioChunk, existingChunks: [AudioChunk]? = nil) throws {
        try validateChunkMetadata(chunk)
        let existing = try existingChunks ?? allChunks(chunk.sessionID)
        for old in existing {
            // Validate before any duration arithmetic, including pre-existing rows.
            try validateChunkMetadata(old)
            guard old.id != chunk.id && old.trackID == chunk.trackID else { continue }
            if old.captureRunID == chunk.captureRunID {
                guard old.sampleRate == chunk.sampleRate, old.channels == chunk.channels else { throw RecorderError.conflict("Capture run format changed") }
                let overlap = chunk.sampleStart < old.sampleStart + old.sampleCount && old.sampleStart < chunk.sampleStart + chunk.sampleCount
                guard !overlap else { throw RecorderError.conflict("Overlapping sample range") }
            }
            guard !(chunk.sessionStartMS < old.sessionStartMS + old.durationMS && old.sessionStartMS < chunk.sessionStartMS + chunk.durationMS) else { throw RecorderError.conflict("Overlapping session time range") }
        }
    }
    private func insertChunk(_ chunk: AudioChunk, placementValidated: Bool = false) throws {
        if let old = try db.rows("SELECT payload FROM chunks WHERE id=?", [chunk.id.uuidString]).first {
            guard try decode(AudioChunk.self,old[0]).sha256 == chunk.sha256 else { throw RecorderError.conflict("Chunk ID/hash collision") }
            return
        }
        if !placementValidated { try validatePlacement(chunk) }
        let payload = try JSONCodec.string(chunk)
        try db.execute("INSERT INTO chunks(id,session_id,payload) VALUES(?,?,?)", [chunk.id.uuidString,chunk.sessionID.uuidString,payload])
        try event(sessionID: chunk.sessionID, kind: "audio.durable", entityID: chunk.id.uuidString, payload: payload)
    }
    /// Returns false for an exact retry or an older revision. A changed same-revision payload is a conflict.
    public func applyTranscript(_ segment: TranscriptSegment) throws -> Bool {
        try applyTranscripts([segment]) > 0
    }
    /// Retraction and replacement are one transaction, including their revision history/outbox.
    public func applyTranscripts(_ segments: [TranscriptSegment]) throws -> Int {
        try locked {
            guard Set(segments.map(\.sessionID)).count <= 1 else { throw RecorderError.invalid("Mixed-session transcript batch") }
            // Resolve clocks before the write transaction. A captured source timestamp stays
            // fixed on retries even if another clock event has arrived in the meantime.
            let context = try segments.first(where: { $0.source == nil }).map { try snapshot($0.sessionID).timeContext }
            return try db.transaction {
                var applied = 0
                for segment in segments { if try applyTranscriptInTransaction(segment, context: context) { applied += 1 } }
                return applied
            }
        }
    }
    private func applyTranscriptInTransaction(_ incoming: TranscriptSegment, context: RecordingTimeContext?) throws -> Bool {
            var segment = incoming
            let current = try session(segment.sessionID)
            guard !current.isTrashed else { throw RecorderError.invalid("휴지통의 전사문은 변경할 수 없습니다.") }
            guard segment.revision > 0, segment.startMS >= 0, segment.endMS >= segment.startMS, segment.orderKey >= 0 else { throw RecorderError.invalid("Transcript range/revision") }
            // Split/merge and re-transcription adoption need their own transaction contract in stage 1/2.
            guard segment.replaces.isEmpty else { throw RecorderError.invalid("Split/merge not implemented in stage 0") }
            let key = [segment.sessionID.uuidString, segment.id.uuidString]
            let row = try db.rows("SELECT payload FROM segments WHERE session_id=? AND id=?",key).first
            if segment.source == nil {
                if let row, let old = try? decode(TranscriptSegment.self, row[0]),
                   old.revision == segment.revision || isCopiedTranscript(old, in: current) {
                    segment = segment.withSource(old.source)
                } else {
                    segment = segment.withSource(TranscriptSourceReference(sessionID: segment.sessionID,
                        sourceRunID: segment.sourceRunID, segmentID: segment.id, revision: segment.revision,
                        startMS: segment.startMS, endMS: segment.endMS, recordedAt: context?.date(atMS: segment.startMS)))
                }
            }
            if let source = segment.source {
                guard source.revision > 0, source.startMS >= 0, source.endMS >= source.startMS,
                      validRecordingDate(source.recordedAtUnixSeconds) else { throw RecorderError.invalid("Transcript source reference") }
                let old = try row.map { try decode(TranscriptSegment.self, $0[0]) }
                if old.map({ isCopiedTranscript($0, in: current) }) != true {
                    guard source.sessionID == segment.sessionID, source.sourceRunID == segment.sourceRunID,
                          source.segmentID == segment.id, source.revision == segment.revision,
                          source.startMS == segment.startMS, source.endMS == segment.endMS else {
                        throw RecorderError.invalid("Original transcript source does not match its revision")
                    }
                }
            }
            let payload = try JSONCodec.string(segment)
            if let row {
                let old = try decode(TranscriptSegment.self,row[0])
                guard old.sourceRunID == segment.sourceRunID else { throw RecorderError.conflict("Use a separate version for re-transcription") }
                if isCopiedTranscript(old, in: current) {
                    guard old.source == segment.source else { throw RecorderError.conflict("Original transcript source cannot change") }
                }
                if segment.revision < old.revision { return false }
                if segment.revision == old.revision {
                    guard payload == row[0] else { throw RecorderError.conflict("Same transcript revision has different content") }
                    return false
                }
                guard old.state != .final || segment.state != .partial else { throw RecorderError.conflict("Final transcript cannot regress to partial") }
            }
                try db.execute("INSERT INTO revisions(session_id,segment_id,revision,payload) VALUES(?,?,?,?)",key + [String(segment.revision),payload])
                try db.execute("INSERT INTO segments(session_id,id,revision,payload) VALUES(?,?,?,?) ON CONFLICT(session_id,id) DO UPDATE SET revision=excluded.revision,payload=excluded.payload",key + [String(segment.revision),payload])
                try event(sessionID: segment.sessionID, kind: "transcript.upsert", entityID: segment.id.uuidString, revision: segment.revision, payload: payload)
                var session = try session(segment.sessionID)
                if session.transcriptionState != "failed" { session.transcriptionState = "partial" }
                try saveSession(session)
            return true
    }
    private func isCopiedTranscript(_ segment: TranscriptSegment, in session: Session) -> Bool {
        segment.source.map { $0.sessionID != session.id || $0.segmentID != segment.id }
            ?? (session.sourceSessionIDs != nil)
    }
    public func markTranscriptionProcessed(_ id: UUID) throws {
        try locked { try db.transaction {
            var s = try session(id)
            guard !s.isTrashed else { throw RecorderError.invalid("휴지통의 전사 상태는 변경할 수 없습니다.") }
            if s.transcriptionState != "failed" {
                let segments = try db.rows("SELECT payload FROM segments WHERE session_id=?", [id.uuidString]).map { try decode(TranscriptSegment.self, $0[0]) }
                s.transcriptionState = segments.contains { $0.state == .partial } ? "partial" : "processed"
                try saveSession(s)
            }
        } }
    }
    public func recordTranscriptionModel(sessionID: UUID, sourceRunID: UUID, modelID: String, modelSHA256: String, offsetMS: Int64) throws {
        try recordTranscriptionEngine(sessionID: sessionID, sourceRunID: sourceRunID, engineID: "handy-whisper",
                                      modelID: modelID, modelSHA256: modelSHA256, offsetMS: offsetMS)
    }
    public func recordTranscriptionEngine(sessionID: UUID, sourceRunID: UUID, engineID: String,
                                         modelID: String, modelSHA256: String?, offsetMS: Int64) throws {
        try locked { try db.transaction {
            let current = try session(sessionID)
            guard !current.isTrashed, offsetMS >= 0, !modelID.isEmpty, !engineID.isEmpty else { throw RecorderError.invalid("Transcription model metadata") }
            var metadata = ["sourceRunID": sourceRunID.uuidString, "engine": engineID,
                "modelID": modelID, "language": "ko", "sessionOffsetMS": String(offsetMS)]
            if let modelSHA256 { metadata["modelSHA256"] = modelSHA256 }
            let payload = try JSONCodec.string(metadata)
            try event(sessionID: sessionID, kind: "transcription.model", entityID: sourceRunID.uuidString, payload: payload)
        } }
    }
    public func recordCaptureRun(sessionID: UUID, runID: UUID, deviceID: String, sampleRate: Int, offsetMS: Int64, wallClockStart: Date? = nil) throws {
        try locked { try db.transaction {
            let current = try session(sessionID)
            guard !current.isTrashed else { throw RecorderError.invalid("휴지통의 기록에는 녹음을 추가할 수 없습니다.") }
            guard offsetMS >= 0, (8_000...192_000).contains(sampleRate), wallClockStart == nil || (wallClockStart!.timeIntervalSince1970.isFinite && abs(wallClockStart!.timeIntervalSince1970) < 253_402_300_800) else { throw RecorderError.invalid("Capture time anchor") }
            let payload = try JSONCodec.string(["runID": runID.uuidString, "deviceID": deviceID, "sampleRate": String(sampleRate), "sessionOffsetMS": String(offsetMS)])
            try event(sessionID: sessionID, kind: "capture.run", entityID: runID.uuidString, payload: payload)
            if let wallClockStart {
                let anchor = RecordingTimeAnchor(sessionID: sessionID, sourceSessionID: sessionID, runID: runID,
                    startMS: offsetMS, wallClockStart: wallClockStart, timezone: current.timezone)
                try event(sessionID: sessionID, kind: "capture.clock", entityID: runID.uuidString, payload: JSONCodec.string(anchor))
            }
        } }
    }
    public func setTranscriptionFailure(_ id: UUID) throws {
        try locked { try db.transaction {
            var s = try session(id)
            guard !s.isTrashed else { throw RecorderError.invalid("휴지통의 전사 상태는 변경할 수 없습니다.") }
            s.transcriptionState = "failed"; try saveSession(s)
        } }
    }
    public func transcriptHistory(sessionID: UUID, segmentID: UUID) throws -> [TranscriptSegment] {
        try locked { try db.rows("SELECT payload FROM revisions WHERE session_id=? AND segment_id=? ORDER BY revision", [sessionID.uuidString,segmentID.uuidString]).map { try decode(TranscriptSegment.self,$0[0]) } }
    }
    public func changes(_ id: UUID, after cursor: ChangeCursor? = nil, limit: Int = 100) throws -> ChangePage {
        try locked {
            let session = try session(id)
            guard (1...1_000).contains(limit) else { throw RecorderError.invalid("Page limit must be 1...1000") }
            if let cursor {
                guard cursor.sessionID == id, cursor.generation == session.generation, cursor.sequence >= 0 else { throw RecorderError.invalid("Cursor scope/generation; load a full snapshot") }
                let maximum = try lastEventSequence(id)
                guard cursor.sequence <= maximum else { throw RecorderError.invalid("Cursor ahead of this store") }
            }
            let rows = try db.rows("SELECT payload FROM events WHERE session_id=? AND seq>? ORDER BY seq LIMIT ?",[id.uuidString,String(cursor?.sequence ?? 0),String(limit + 1)])
            let events = try rows.prefix(limit).map { try decode(ChangeEvent.self,$0[0]) }
            return ChangePage(events: events, cursor: ChangeCursor(sessionID: id,generation: session.generation,sequence: events.last?.sequence ?? cursor?.sequence ?? 0), hasMore: rows.count > limit)
        }
    }
    public func snapshot(_ id: UUID) throws -> Snapshot {
        try locked { try db.transaction {
            let session = try session(id)
            let audio = try allChunks(id)
            // Validate before duration arithmetic so damaged metadata cannot trap snapshot/merge.
            for chunk in audio { try validateChunkMetadata(chunk) }
            let segments = try db.rows("SELECT payload FROM segments WHERE session_id=?",[id.uuidString]).map { try decode(TranscriptSegment.self,$0[0]) }.filter { $0.state != .retracted }.sorted { ($0.orderKey,$0.startMS,$0.id.uuidString) < ($1.orderKey,$1.startMS,$1.id.uuidString) }
            let events = try db.rows("SELECT payload FROM events WHERE session_id=? ORDER BY seq",[id.uuidString]).map { try decode(ChangeEvent.self,$0[0]) }
            let seq = events.last?.sequence ?? 0
            return Snapshot(schemaVersion: 1, session: session, versionID: "\(session.generation.uuidString):\(seq)", cursor: ChangeCursor(sessionID: id,generation: session.generation,sequence: seq), audio: audio, segments: segments, gaps: try allGaps(id), events: events, recordedDurationMS: audio.filter { $0.integrity == "verified" }.reduce(0) { $0 + $1.durationMS }, lastDurableEndMS: audio.filter { $0.integrity == "verified" }.map { $0.sessionStartMS + $0.durationMS }.max() ?? 0, generatedAt: Date())
        } }
    }
    public func bookmarks(sessionID: UUID) throws -> [RecordingBookmark] { try snapshot(sessionID).bookmarks }
    public func timeContext(sessionID: UUID) throws -> RecordingTimeContext { try snapshot(sessionID).timeContext }

    /// observedElapsedMS comes from the recorder's monotonic clock captured at the click.
    @discardableResult public func addBookmark(sessionID: UUID, positionMS: Int64, label: String = "중요 지점", observedElapsedMS: Int64? = nil) throws -> RecordingBookmark {
        try locked {
            let value = try snapshot(sessionID)
            guard !value.session.isTrashed else { throw RecorderError.invalid("휴지통의 기록에는 중요 지점을 추가할 수 없습니다.") }
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 500, positionMS >= 0 else { throw RecorderError.invalid("중요 지점의 위치와 이름을 확인해 주세요.") }
            var boundary = value.lastCaptureBoundaryMS
            if value.session.captureState == .recording, let observedElapsedMS {
                guard observedElapsedMS >= 0 else { throw RecorderError.invalid("녹음 경과 시간이 올바르지 않습니다.") }
                boundary = max(boundary, observedElapsedMS)
            }
            guard positionMS <= boundary else { throw RecorderError.invalid("기록 범위를 벗어난 중요 지점입니다.") }
            let item = RecordingBookmark(sessionID: sessionID, positionMS: positionMS, label: text)
            try db.transaction { try event(sessionID: sessionID, kind: "bookmark.added", entityID: item.id.uuidString, payload: JSONCodec.string(item)) }
            return item
        }
    }
    /// Repeating a removal is an idempotent retry. The original add/remove events remain available.
    public func removeBookmark(sessionID: UUID, bookmarkID: UUID) throws {
        try locked {
            let value = try snapshot(sessionID)
            guard !value.session.isTrashed else { throw RecorderError.invalid("휴지통의 중요 지점은 변경할 수 없습니다.") }
            guard let item = value.bookmarks.first(where: { $0.id == bookmarkID }) else { return }
            try db.transaction { try event(sessionID: sessionID, kind: "bookmark.removed", entityID: item.id.uuidString, payload: JSONCodec.string(item)) }
        }
    }
    public func pendingEventCount() throws -> Int { try locked { Int(try db.rows("SELECT COUNT(*) FROM outbox WHERE state='pending'")[0][0])! } }
}

extension RecorderStore {
    /// Full reconciliation for callers that need the entire store checked before returning.
    public func recover() throws -> RecoveryReport {
        try locked { try recoverSessions(try listSessions()) }
    }

    /// Resolve abandoned capture state before another recording can use the store.
    public func recoverInterruptedSessions() throws -> RecoveryReport {
        try locked {
            let unfinished = try listSessions().filter { $0.captureState == .recording || $0.captureState == .paused }
            return try recoverSessions(unfinished)
        }
    }

    /// Recover any uncommitted audio before a closed session is resumed or used as a merge source.
    public func recoverPendingAudio(in id: UUID) throws -> RecoveryReport {
        let files = recoveryFiles(id)
        let intents = audioIntents(in: files)
        return try locked {
            var report = RecoveryReport()
            guard try isClosedRecord(id) else { return report }
            let sequence = try lastEventSequence(id)
            let registered = Set(try db.rows("SELECT id FROM chunks WHERE session_id=?", [id.uuidString]).map { $0[0] })
            let wavSpools = Set(files.filter { $0.lastPathComponent.hasSuffix(".wav.partial") }.map {
                $0.deletingPathExtension().deletingPathExtension().lastPathComponent
            })
            let pending = intents.filter {
                let chunkID = audioIntentID($0)
                return !registered.contains(chunkID) || wavSpools.contains(chunkID)
            }
            try recoverIntents(pending, sessionID: id, report: &report)
            try recordOrphanAudio(in: files, sessionID: id, report: &report)
            try reconcileAudioGaps(id)
            if !report.hasFindings, try lastEventSequence(id) > sequence {
                report.issues.append("Recorded missing audio intervals: \(id)")
            }
            return report
        }
    }

    /// Yield between groups of files. Keep WAV reads and hashing outside the writer lock.
    @concurrent public func reviewClosedSession(
        _ id: UUID, beforeBatch: @Sendable () async throws -> Void
    ) async throws -> RecoveryReport {
        try await beforeBatch()
        try Task.checkCancellation()
        var report = try recoverPendingAudio(in: id)
        let chunks = try locked {
            guard try isClosedRecord(id) else { return [AudioChunk]() }
            return try allChunks(id).filter { $0.integrity == "verified" }
        }
        let batchSize = 16
        for batchStart in stride(from: 0, to: chunks.count, by: batchSize) {
            try await beforeBatch()
            try Task.checkCancellation()
            guard try locked({ try isClosedRecord(id) }) else { break }
            let batch = chunks[batchStart..<min(batchStart + batchSize, chunks.count)]
            let damaged = try batch.filter { chunk in
                try validateChunkMetadata(chunk)
                return !audioFileIsValid(chunk)
            }
            guard !damaged.isEmpty else { continue }
            report.damagedChunks += try locked {
                guard try isClosedRecord(id) else { return 0 }
                var count = 0
                for chunk in damaged {
                    let row = try db.rows("SELECT payload FROM chunks WHERE id=?", [chunk.id.uuidString]).first
                    guard let row, try decode(AudioChunk.self, row[0]) == chunk else { continue }
                    if try markAudioDamaged(chunk, sessionID: id) { count += 1 }
                }
                return count
            }
        }
        return report
    }

    private func isClosedRecord(_ id: UUID) throws -> Bool {
        let value = try session(id)
        return !value.isTrashed && (value.captureState == .ended || value.captureState == .interrupted)
    }

    private func recoverSessions(_ sessions: [Session]) throws -> RecoveryReport {
        var report = RecoveryReport()
        for original in sessions {
            let id = original.id
            let files = recoveryFiles(id)
            try recoverIntents(audioIntents(in: files), sessionID: id, report: &report)
            for chunk in try allChunks(id) {
                try validateChunkMetadata(chunk)
                if !audioFileIsValid(chunk), try markAudioDamaged(chunk, sessionID: id) {
                    report.damagedChunks += 1
                }
            }
            try recordOrphanAudio(in: files, sessionID: id, report: &report)
            try reconcileAudioGaps(id)
            if original.captureState == .recording || original.captureState == .paused {
                var session = try session(id)
                try db.transaction {
                    let start = try lastAudioEnd(id)
                    try setGap(Gap(id: "interrupted:\(id):\(session.generation)", sessionID: id, startMS: start, endMS: nil, kind: "interruption", reason: "unclean_shutdown_tail_and_restart_interval_unknown", certainty: "estimated"))
                    session.captureState = .interrupted
                    try saveSession(session)
                }
                report.interruptedSessions += 1
            }
        }
        return report
    }

    private func recoveryFiles(_ id: UUID) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: audioDirectory(id), includingPropertiesForKeys: nil)) ?? []
    }

    private func audioIntents(in files: [URL]) -> [URL] {
        files.filter { $0.lastPathComponent.hasSuffix(".chunk.json") }
    }

    private func audioIntentID(_ file: URL) -> String {
        String(file.lastPathComponent.dropLast(".chunk.json".count))
    }

    private func recoverIntents(_ intents: [URL], sessionID id: UUID, report: inout RecoveryReport) throws {
        for intentURL in intents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let data = try Data(contentsOf: intentURL)
                let prepared = try? JSONCodec.decode(PreparedOpusCapture.self, from: data)
                let intent = try prepared?.opus ?? JSONCodec.decode(AudioChunk.self, from: data)
                guard intent.sessionID == id, intentURL.lastPathComponent == "\(intent.id.uuidString).chunk.json" else { throw RecorderError.invalid("Mismatched audio intent") }
                try validateChunkMetadata(intent)
                let finalURL = root.appendingPathComponent(intent.relativePath)
                let partialURL = finalURL.appendingPathExtension("partial")
                let opusStaging = finalURL.deletingPathExtension().appendingPathExtension("pending.caf")
                let wavSpool = finalURL.deletingPathExtension().appendingPathExtension("wav.partial")
                let manager = FileManager.default
                if let row = try db.rows("SELECT payload FROM chunks WHERE id=?", [intent.id.uuidString]).first {
                    if intent.storageFormat == .caf, manager.fileExists(atPath: wavSpool.path),
                       try decode(AudioChunk.self, row[0]) == intent, audioFileIsValid(intent) {
                        try? removeStagedAudioIfPresent(wavSpool)
                    }
                    continue
                }
                try validatePlacement(intent)
                if let prepared {
                    try recoverPreparedOpus(prepared, intentURL: intentURL, wavSpool: wavSpool, opusStaging: opusStaging, finalURL: finalURL, report: &report)
                    continue
                }
                let recoveredURL = finalURL.deletingPathExtension().appendingPathExtension("recovered.json")
                if intent.storageFormat == .wav, FileManager.default.fileExists(atPath: recoveredURL.path), FileManager.default.fileExists(atPath: finalURL.path) {
                    var recovered = try JSONCodec.decode(AudioChunk.self, from: Data(contentsOf: recoveredURL))
                    guard recovered.id == intent.id, recovered.sessionID == id,
                          recovered.source == nil || recovered.source == intent.source else { throw RecorderError.invalid("Mismatched recovery descriptor") }
                    recovered.source = intent.source
                    try validatePlacement(recovered)
                    try recovered.validateAudio(at: finalURL)
                    try db.transaction {
                        try insertChunk(recovered)
                        if recovered.sampleCount < intent.sampleCount {
                            try setGap(Gap(id: "truncated:\(intent.id)", sessionID: id, startMS: intent.sessionStartMS + recovered.durationMS, endMS: intent.sessionStartMS + intent.durationMS, kind: "audio_missing", reason: "partial_file_truncated", certainty: "known"))
                        }
                    }
                    report.importedChunks += 1
                } else if FileManager.default.fileExists(atPath: finalURL.path) {
                    try intent.validateAudio(at: finalURL)
                    try db.transaction { try insertChunk(intent) }
                    report.importedChunks += 1
                } else if intent.storageFormat == .wav, FileManager.default.fileExists(atPath: partialURL.path) {
                    let partial = try Data(contentsOf: partialURL)
                    let pcm = try WaveFile.decode(partial, allowTruncated: true)
                    guard pcm.sampleRate == intent.sampleRate, pcm.channels == intent.channels else { throw RecorderError.invalid("Partial format mismatch") }
                    // A complete partial file is promoted only after its original hash is verified.
                    if !pcm.truncated { _ = try intent.verifiedWave(at: partialURL) }
                    let data = try WaveFile.encode(samples: pcm.samples, sampleRate: pcm.sampleRate, channels: pcm.channels)
                    let recovered = AudioChunk(id: intent.id, sessionID: id, captureRunID: intent.captureRunID, trackID: intent.trackID, sampleStart: intent.sampleStart, sampleCount: Int64(pcm.samples.count / pcm.channels), sampleRate: pcm.sampleRate, channels: pcm.channels, sessionStartMS: intent.sessionStartMS, relativePath: intent.relativePath, sha256: WaveFile.sha256(data), byteCount: data.count, durableAt: Date(), integrity: "verified", source: intent.source)
                    // Persist recovery metadata first; keep the original partial and intent untouched.
                    try DurableFile.atomic(try JSONCodec.encode(recovered), to: recoveredURL)
                    try DurableFile.atomic(data, to: finalURL)
                    try db.transaction {
                        try insertChunk(recovered)
                        if pcm.truncated {
                            try setGap(Gap(id: "truncated:\(intent.id)", sessionID: id, startMS: intent.sessionStartMS + recovered.durationMS, endMS: intent.sessionStartMS + intent.durationMS, kind: "audio_missing", reason: "partial_file_truncated", certainty: "known"))
                        }
                    }
                    try? removeStagedAudioIfPresent(opusStaging)
                    report.salvagedChunks += 1
                } else {
                    try db.transaction { try setGap(Gap(id: "unwritten:\(intent.id)", sessionID: id, startMS: intent.sessionStartMS, endMS: intent.sessionStartMS + intent.durationMS, kind: "audio_missing", reason: "intent_without_audio", certainty: "known")) }
                }
            } catch {
                report.issues.append("\(id.uuidString)/\(intentURL.lastPathComponent): \(error)")
                let issueID = WaveFile.sha256(Data(intentURL.lastPathComponent.utf8))
                try db.transaction { try setGap(Gap(id: "unreadable:\(id):\(issueID)", sessionID: id, startMS: 0, endMS: nil, kind: "recovery_review", reason: "audio_intent_or_file_unreadable", certainty: "unknown")) }
            }
        }
    }

    private func recoverPreparedOpus(_ prepared: PreparedOpusCapture, intentURL: URL, wavSpool: URL,
                                     opusStaging: URL, finalURL: URL, report: inout RecoveryReport) throws {
        let opus = prepared.opus
        let wav = prepared.wav
        try validateChunkMetadata(wav)
        guard opus.storageFormat == .caf, wav.storageFormat == .wav,
              wav.id == opus.id, wav.sessionID == opus.sessionID, wav.captureRunID == opus.captureRunID,
              wav.sampleStart == opus.sampleStart, wav.sampleCount == opus.sampleCount,
              wav.sampleRate == opus.sampleRate, wav.channels == opus.channels,
              wav.sessionStartMS == opus.sessionStartMS, wav.source == opus.source else {
            throw RecorderError.invalid("Mismatched Opus recovery descriptors")
        }
        let manager = FileManager.default
        let encoded = manager.fileExists(atPath: finalURL.path) ? finalURL : opusStaging
        if (try? opus.validateAudio(at: encoded)) != nil {
            if encoded != finalURL {
                try manager.moveItem(at: encoded, to: finalURL)
                try DurableFile.syncDirectory(finalURL.deletingLastPathComponent())
            }
            try db.transaction { try insertChunk(opus) }
            try? removeStagedAudioIfPresent(wavSpool)
            report.importedChunks += 1
        } else if (try? wav.verifiedWave(at: wavSpool)) != nil {
            let wavURL = root.appendingPathComponent(wav.relativePath)
            try removeStagedAudioIfPresent(encoded)
            try DurableFile.atomic(try JSONCodec.encode(wav), to: intentURL)
            try manager.moveItem(at: wavSpool, to: wavURL)
            try DurableFile.syncDirectory(wavURL.deletingLastPathComponent())
            try db.transaction { try insertChunk(wav) }
            report.salvagedChunks += 1
        } else {
            try db.transaction {
                try setGap(Gap(id: "unreadable-opus:\(opus.id)", sessionID: opus.sessionID, startMS: opus.sessionStartMS,
                               endMS: opus.sessionStartMS + opus.durationMS, kind: "audio_missing",
                               reason: "incomplete_opus_and_wav_backup", certainty: "known"))
            }
            report.issues.append("Opus and WAV backup could not be verified: \(opus.id)")
        }
    }

    private func audioFileIsValid(_ chunk: AudioChunk) -> Bool {
        do {
            try chunk.validateAudio(at: sourceAudioURL(chunk))
            return true
        } catch { return false }
    }

    private func markAudioDamaged(_ original: AudioChunk, sessionID id: UUID) throws -> Bool {
        guard original.integrity != "damaged" else { return false }
        var chunk = original
        chunk.integrity = "damaged"
        try db.transaction {
            let payload = try JSONCodec.string(chunk)
            try db.execute("UPDATE chunks SET payload=? WHERE id=?", [payload, chunk.id.uuidString])
            try event(sessionID: id, kind: "audio.damaged", entityID: chunk.id.uuidString, payload: payload)
            try setGap(Gap(id: "damaged:\(chunk.id)", sessionID: id, startMS: chunk.sessionStartMS, endMS: chunk.sessionStartMS + chunk.durationMS, kind: "audio_damaged", reason: "missing_file_or_hash_mismatch", certainty: "known"))
        }
        return true
    }

    private func recordOrphanAudio(in files: [URL], sessionID id: UUID, report: inout RecoveryReport) throws {
        let knownNames = Set(audioIntents(in: files).map(audioIntentID))
        for file in files where file.pathExtension == "wav" && !knownNames.contains(file.deletingPathExtension().lastPathComponent) {
            report.issues.append("Unidentified audio preserved: \(id)/\(file.lastPathComponent)")
            try db.transaction { try setGap(Gap(id: "orphan:\(id):\(file.lastPathComponent)", sessionID: id, startMS: 0, endMS: nil, kind: "recovery_review", reason: "unidentified_audio_preserved", certainty: "unknown")) }
        }
    }

    private func reconcileAudioGaps(_ id: UUID) throws {
        try db.transaction {
            var previousEnd: Int64 = 0
            for chunk in try allChunks(id) {
                try validateChunkMetadata(chunk)
                try recordUncoveredGap(sessionID: id, from: previousEnd, to: chunk.sessionStartMS)
                previousEnd = max(previousEnd, chunk.sessionStartMS + chunk.durationMS)
            }
        }
    }


}

extension RecorderStore {
    private func requireClosedRecord(_ session: Session) throws {
        guard !session.isTrashed else { throw RecorderError.invalid("휴지통에서 복원한 뒤 기록을 편집해 주세요.") }
        guard session.captureState == .ended || session.captureState == .interrupted else {
            throw RecorderError.invalid("녹음을 종료한 뒤 기록을 편집해 주세요.")
        }
    }

    /// Changes display metadata without touching audio, transcript revisions, or identity.
    public func renameSession(_ id: UUID, title: String) throws {
        try locked {
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw RecorderError.invalid("기록 이름을 입력해 주세요.") }
            var record = try session(id)
            try requireClosedRecord(record)
            guard record.title != name else { return }
            let oldTitle = record.title
            record.title = name
            try db.transaction {
                try saveSession(record)
                try event(sessionID: id, kind: "session.renamed", entityID: id.uuidString,
                          payload: JSONCodec.string(["oldTitle": oldTitle, "title": name]))
            }
        }
    }

    /// Moves records to the local trash without deleting audio, revisions, or history.
    public func trashSessions(_ ids: [UUID]) throws { try setTrash(ids, trashed: true) }
    public func restoreSessions(_ ids: [UUID]) throws { try setTrash(ids, trashed: false) }
    private func setTrash(_ ids: [UUID], trashed: Bool) throws {
        try locked {
            guard !ids.isEmpty, Set(ids).count == ids.count else { throw RecorderError.invalid("서로 다른 기록을 선택해 주세요.") }
            var records = try ids.map { try session($0) }
            guard records.allSatisfy({ $0.captureState != .recording && $0.captureState != .paused }) else {
                throw RecorderError.invalid("녹음 중이거나 일시 정지된 기록은 휴지통으로 이동하거나 복원할 수 없습니다.")
            }
            let now = Date()
            try db.transaction {
                for index in records.indices where records[index].isTrashed != trashed {
                    records[index].trashedAt = trashed ? now : nil
                    try saveSession(records[index])
                    try event(sessionID: records[index].id, kind: trashed ? "session.trashed" : "session.restored",
                              entityID: records[index].id.uuidString, payload: JSONCodec.string(records[index]))
                }
            }
        }
    }

    private struct MergeSource: Codable {
        let sessionID: UUID
        let offsetMS: Int64
        let durationMS: Int64
        let chunkIDs: [String: String]
        let segmentIDs: [String: String]
        let runIDs: [String: String]
        let gapIDs: [String: String]
        let bookmarkIDs: [String: String]?
    }
    private struct MergeProvenance: Codable {
        let sourceSessionIDs: [UUID]
        let sources: [MergeSource]
    }
    /// Resolving old event-only origins is read-only; source records are never rewritten.
    func sourceManifest(_ value: Snapshot) throws -> RecordingSourceManifest {
        let context = value.timeContext
        return RecordingSourceManifest(sessionID: value.session.id,
            audio: try value.audio.map { RecordingSourceManifest.AudioEntry(chunkID: $0.id,
                source: try resolveAudioSource($0, in: value, context: context), sampleCount: $0.sampleCount) },
            segments: try value.segments.map { RecordingSourceManifest.TranscriptEntry(segmentID: $0.id,
                source: try resolveTranscriptSource($0, in: value, context: context)) })
    }
    private func legacyMergeSource(in snapshot: Snapshot, currentID: UUID, audio: Bool) -> (MergeSource, UUID)? {
        guard let event = snapshot.events.last(where: { $0.kind == "session.merged" }),
              let provenance = try? decode(MergeProvenance.self, event.payloadJSON) else { return nil }
        for source in provenance.sources {
            let mapping = audio ? source.chunkIDs : source.segmentIDs
            if let pair = mapping.first(where: { $0.value == currentID.uuidString }), let original = UUID(uuidString: pair.key) {
                return (source, original)
            }
        }
        return nil
    }
    private func resolveAudioSource(_ chunk: AudioChunk, in value: Snapshot, context: RecordingTimeContext? = nil, visited: Set<UUID> = []) throws -> AudioSourceReference? {
        if let source = chunk.source { return source }
        guard !visited.contains(value.session.id), visited.count < 64 else { return nil }
        if value.session.sourceSessionIDs != nil || value.events.contains(where: { $0.kind == "session.merged" }) {
            // Older merged files have only event mappings. Follow those mappings back
            // instead of assigning the merged record's identity to original audio.
            guard let (mapping, id) = legacyMergeSource(in: value, currentID: chunk.id, audio: true),
                  let original = try? snapshot(mapping.sessionID),
                  let old = original.audio.first(where: { $0.id == id }),
                  old.sha256 == chunk.sha256, old.sampleCount == chunk.sampleCount,
                  old.sampleStart == chunk.sampleStart, old.sampleRate == chunk.sampleRate,
                  mapping.runIDs[old.captureRunID.uuidString] == chunk.captureRunID.uuidString,
                  try addingTime(old.sessionStartMS, mapping.offsetMS) == chunk.sessionStartMS else { return nil }
            return try resolveAudioSource(old, in: original, visited: visited.union([value.session.id]))
        }
        let anchor = (context ?? value.timeContext).anchors.first { $0.runID == chunk.captureRunID }
        // The anchor is the first sample of the run. Use sample coordinates to avoid
        // accumulating integer-millisecond rounding at fractional sample boundaries.
        let recordedAt = anchor.map { $0.wallClockStart.addingTimeInterval(Double(chunk.sampleStart) / Double(chunk.sampleRate)) }
        return AudioSourceReference(sessionID: chunk.sessionID, captureRunID: chunk.captureRunID, chunkID: chunk.id,
            sessionStartMS: chunk.sessionStartMS, sampleStart: chunk.sampleStart, sampleRate: chunk.sampleRate, recordedAt: recordedAt)
    }
    private func resolveTranscriptSource(_ segment: TranscriptSegment, in value: Snapshot, context: RecordingTimeContext? = nil, visited: Set<UUID> = []) throws -> TranscriptSourceReference? {
        if let source = segment.source { return source }
        guard !visited.contains(value.session.id), visited.count < 64 else { return nil }
        if value.session.sourceSessionIDs != nil || value.events.contains(where: { $0.kind == "session.merged" }) {
            guard let (mapping, id) = legacyMergeSource(in: value, currentID: segment.id, audio: false),
                  let original = try? snapshot(mapping.sessionID) else { return nil }
            // A source transcript may have been revised since the old merge. Recover
            // only the unique revision that actually matches the copied sentence.
            let candidates = try transcriptHistory(sessionID: mapping.sessionID, segmentID: id).filter {
                $0.text == segment.text && $0.state == segment.state && $0.speaker == segment.speaker
                    && mapping.runIDs[$0.sourceRunID.uuidString] == segment.sourceRunID.uuidString
                    && (try? addingTime($0.startMS, mapping.offsetMS)) == segment.startMS
                    && (try? addingTime($0.endMS, mapping.offsetMS)) == segment.endMS
            }
            guard candidates.count == 1, let old = candidates.first else { return nil }
            return try resolveTranscriptSource(old, in: original, visited: visited.union([value.session.id]))
        }
        return TranscriptSourceReference(sessionID: segment.sessionID, sourceRunID: segment.sourceRunID,
            segmentID: segment.id, revision: segment.revision, startMS: segment.startMS, endMS: segment.endMS,
            recordedAt: (context ?? value.timeContext).date(atMS: segment.startMS))
    }
    private func addingTime(_ time: Int64, _ offset: Int64) throws -> Int64 {
        let (value, overflow) = time.addingReportingOverflow(offset)
        guard time >= 0, offset >= 0, !overflow else { throw RecorderError.invalid("기록의 시간 범위가 올바르지 않습니다.") }
        return value
    }
    private func sourceAudioURL(_ chunk: AudioChunk) throws -> URL {
        try validateChunkMetadata(chunk)
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let expected = base.appendingPathComponent(chunk.relativePath).standardizedFileURL
        let actual = root.appendingPathComponent(chunk.relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard actual == expected, actual.path.hasPrefix(base.path + "/"),
              try actual.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw RecorderError.invalid("원본 오디오 경로를 확인할 수 없습니다.")
        }
        return actual
    }

    /// Creates an independent ended record. Input order is the explicit playback order.
    /// Pending audio is recovered before copying. The merge preserves its sources.
    public func mergeSessions(_ ids: [UUID], title: String) throws -> Session {
        try locked {
            guard ids.count >= 2, Set(ids).count == ids.count else { throw RecorderError.invalid("합칠 기록을 두 개 이상, 중복 없이 선택해 주세요.") }
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RecorderError.invalid("합친 기록의 제목을 입력해 주세요.") }
            let sessions = try ids.map { try session($0) }
            for source in sessions { try requireClosedRecord(source) }
            let first = sessions[0]
            guard sessions.allSatisfy({ $0.companyID == first.companyID && $0.projectID == first.projectID }) else {
                throw RecorderError.invalid("같은 업체와 프로젝트의 기록만 합칠 수 있습니다.")
            }
            // A merge can be requested before the app's idle recovery has reviewed these sources.
            for id in ids { _ = try recoverPendingAudio(in: id) }
            let sources = try ids.map { try snapshot($0) }
            var merged = Session(title: title, companyID: first.companyID, projectID: first.projectID, kind: first.kind, round: first.round)
            merged.captureState = .ended; merged.endedAt = Date(); merged.sourceSessionIDs = ids
            if sources.contains(where: { $0.session.transcriptionState == "failed" }) { merged.transcriptionState = "failed" }
            else if sources.allSatisfy({ $0.session.transcriptionState == "not_started" && $0.segments.isEmpty }) { merged.transcriptionState = "not_started" }
            else if sources.allSatisfy({ $0.session.transcriptionState == "processed" && !$0.segments.contains { $0.state == .partial } }) { merged.transcriptionState = "processed" }
            // Final sentences alone do not prove the source run finished. A mixed
            // processed/unstarted batch also still contains unprocessed material.
            else { merged.transcriptionState = "partial" }
            var chunks: [AudioChunk] = [], segments: [TranscriptSegment] = [], gaps: [Gap] = [], provenance: [MergeSource] = []
            var copiedBookmarks: [RecordingBookmark] = []
            var copiedAnchors: [RecordingTimeAnchor] = []
            var sourceFiles: [UUID: URL] = [:]
            var offset: Int64 = 0, nextOrder: Int64 = 0
            for source in sources {
                let sourceContext = source.timeContext
                var boundary: Int64 = 0
                var previousAudioEnd: Int64 = 0
                var runLast: [UUID: AudioChunk] = [:]
                // Snapshot audio is sorted by session time. One pass validates placement and format,
                // avoiding repeated database scans for long recordings.
                for chunk in source.audio {
                    guard chunk.sessionID == source.session.id else { throw RecorderError.invalid("원본 오디오의 기록 식별자가 올바르지 않습니다.") }
                    guard chunk.integrity == "verified" else { throw RecorderError.invalid("손상된 오디오가 있는 기록은 합칠 수 없습니다.") }
                    let url = try sourceAudioURL(chunk)
                    try chunk.validateAudio(at: url)
                    guard chunk.sessionStartMS >= previousAudioEnd else { throw RecorderError.invalid("원본 오디오의 시간이 서로 겹칩니다.") }
                    if let previous = runLast[chunk.captureRunID] {
                        guard previous.sampleRate == chunk.sampleRate, previous.channels == chunk.channels,
                              chunk.sampleStart >= previous.sampleStart + previous.sampleCount else {
                            throw RecorderError.invalid("원본 오디오의 샘플 범위나 형식이 올바르지 않습니다.")
                        }
                    }
                    runLast[chunk.captureRunID] = chunk
                    sourceFiles[chunk.id] = url
                    previousAudioEnd = try addingTime(chunk.sessionStartMS, chunk.durationMS)
                    boundary = max(boundary, previousAudioEnd)
                }
                for gap in source.gaps {
                    guard gap.sessionID == source.session.id, gap.startMS >= 0, gap.endMS == nil || gap.endMS! >= gap.startMS else { throw RecorderError.invalid("원본 기록의 공백 시간이 올바르지 않습니다.") }
                    boundary = max(boundary, gap.endMS ?? gap.startMS)
                }
                for segment in source.segments {
                    guard segment.sessionID == source.session.id, segment.startMS >= 0, segment.endMS >= segment.startMS else { throw RecorderError.invalid("원본 전사문의 시간이 올바르지 않습니다.") }
                    boundary = max(boundary, segment.endMS)
                }
                for bookmark in source.bookmarks { boundary = max(boundary, bookmark.positionMS) }
                var runIDs: [UUID: UUID] = [:], chunkIDs: [String: String] = [:], segmentIDs: [UUID: UUID] = [:], gapIDs: [String: String] = [:]
                for run in source.audio.map(\.captureRunID) + source.segments.map(\.sourceRunID) + source.timeContext.anchors.map(\.runID) { if runIDs[run] == nil { runIDs[run] = UUID() } }
                for segment in source.segments { segmentIDs[segment.id] = UUID() }
                // Include historical replacement IDs in the provenance map, without copying retired text into the visible transcript.
                for id in source.segments.flatMap(\.replaces) { if segmentIDs[id] == nil { segmentIDs[id] = UUID() } }
                for old in source.audio {
                    guard let format = old.storageFormat else { throw RecorderError.invalid("Audio path") }
                    let id = UUID(); chunkIDs[old.id.uuidString] = id.uuidString
                    chunks.append(AudioChunk(id: id, sessionID: merged.id, captureRunID: runIDs[old.captureRunID]!, trackID: old.trackID,
                                             sampleStart: old.sampleStart, sampleCount: old.sampleCount, sampleRate: old.sampleRate, channels: old.channels,
                                             sessionStartMS: try addingTime(old.sessionStartMS, offset), relativePath: format.path(sessionID: merged.id, chunkID: id),
                                             sha256: old.sha256, byteCount: old.byteCount, durableAt: Date(), integrity: "verified",
                                             source: try resolveAudioSource(old, in: source, context: sourceContext)))
                }
                for old in source.segments {
                    segments.append(TranscriptSegment(id: segmentIDs[old.id]!, sessionID: merged.id, sourceRunID: runIDs[old.sourceRunID]!, revision: 1,
                                                      orderKey: nextOrder, startMS: try addingTime(old.startMS, offset), endMS: try addingTime(old.endMS, offset),
                                                      text: old.text, state: old.state, replaces: old.replaces.map { segmentIDs[$0]! }, speaker: old.speaker,
                                                      source: try resolveTranscriptSource(old, in: source, context: sourceContext)))
                    nextOrder = try addingTime(nextOrder, 1)
                }
                for old in source.gaps {
                    let id = UUID().uuidString; gapIDs[old.id] = id
                    gaps.append(Gap(id: id, sessionID: merged.id, startMS: try addingTime(old.startMS, offset),
                                    endMS: try addingTime(old.endMS ?? boundary, offset), kind: old.kind, reason: old.reason, certainty: old.certainty))
                }
                var bookmarkIDs: [String: String] = [:]
                for old in source.bookmarks {
                    let id = UUID(); bookmarkIDs[old.id.uuidString] = id.uuidString
                    copiedBookmarks.append(RecordingBookmark(id: id, sessionID: merged.id,
                        positionMS: try addingTime(old.positionMS, offset), label: old.label, createdAt: old.createdAt,
                        sourceBookmarkID: old.sourceBookmarkID ?? old.id, sourceSessionID: old.sourceSessionID ?? source.session.id))
                }
                for old in source.timeContext.anchors {
                    copiedAnchors.append(RecordingTimeAnchor(sessionID: merged.id, sourceSessionID: old.sourceSessionID,
                        runID: runIDs[old.runID]!, startMS: try addingTime(old.startMS, offset),
                        endMS: try addingTime(min(old.endMS ?? boundary, boundary), offset),
                        wallClockStart: old.wallClockStart, timezone: old.timezone))
                }
                provenance.append(MergeSource(sessionID: source.session.id, offsetMS: offset, durationMS: boundary,
                                              chunkIDs: chunkIDs, segmentIDs: Dictionary(uniqueKeysWithValues: segmentIDs.map { ($0.key.uuidString, $0.value.uuidString) }),
                                              runIDs: Dictionary(uniqueKeysWithValues: runIDs.map { ($0.key.uuidString, $0.value.uuidString) }), gapIDs: gapIDs, bookmarkIDs: bookmarkIDs))
                offset = try addingTime(offset, boundary)
            }
            let manager = FileManager.default
            let sessionsDirectory = root.appendingPathComponent("sessions", isDirectory: true)
            try manager.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard sessionsDirectory.resolvingSymlinksInPath().standardizedFileURL.path == root.resolvingSymlinksInPath().appendingPathComponent("sessions").standardizedFileURL.path else {
                throw RecorderError.invalid("저장 경로를 확인할 수 없습니다.")
            }
            let ownedDirectory = sessionsDirectory.appendingPathComponent(merged.id.uuidString, isDirectory: true)
            try manager.createDirectory(at: ownedDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var committed = false
            defer { if !committed { try? manager.removeItem(at: ownedDirectory) } }
            try manager.createDirectory(at: audioDirectory(merged.id), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let oldChunks = Dictionary(uniqueKeysWithValues: sources.flatMap(\.audio).map { ($0.id.uuidString, $0) })
            let newToOld = Dictionary(uniqueKeysWithValues: provenance.flatMap { source in source.chunkIDs.map { ($0.value, $0.key) } })
            for chunk in chunks {
                let old = oldChunks[newToOld[chunk.id.uuidString]!]!
                let data = try old.verifiedAudioData(at: sourceFiles[old.id]!)
                let url = root.appendingPathComponent(chunk.relativePath)
                try DurableFile.write(data, to: url)
                try DurableFile.atomic(try JSONCodec.encode(chunk), to: url.deletingPathExtension().appendingPathExtension("chunk.json"))
            }
            try DurableFile.syncDirectory(audioDirectory(merged.id))
            try DurableFile.syncDirectory(ownedDirectory)
            try DurableFile.syncDirectory(sessionsDirectory)
            try db.transaction {
                let payload = try JSONCodec.string(merged)
                try db.execute("INSERT INTO sessions(id,payload) VALUES(?,?)", [merged.id.uuidString, payload])
                try event(sessionID: merged.id, kind: "session.created", entityID: merged.id.uuidString, payload: payload)
                // The complete source batches and the checked, consecutive time shifts above
                // establish the same metadata/run/non-overlap invariants as validatePlacement.
                for chunk in chunks { try insertChunk(chunk, placementValidated: true) }
                for segment in segments { try insertCopiedSegment(segment) }
                for gap in gaps { try setGap(gap) }
                for item in copiedBookmarks { try event(sessionID: merged.id, kind: "bookmark.added", entityID: item.id.uuidString, payload: JSONCodec.string(item)) }
                for anchor in copiedAnchors { try event(sessionID: merged.id, kind: "capture.clock", entityID: anchor.runID.uuidString, payload: JSONCodec.string(anchor)) }
                try event(sessionID: merged.id, kind: "session.merged", entityID: merged.id.uuidString,
                          payload: JSONCodec.string(MergeProvenance(sourceSessionIDs: ids, sources: provenance)))
            }
            committed = true
            return merged
        }
    }

    private func currentSegments(_ id: UUID) throws -> [TranscriptSegment] {
        try db.rows("SELECT payload FROM segments WHERE session_id=?", [id.uuidString]).map { try decode(TranscriptSegment.self, $0[0]) }
    }
    private func visibleSegments(_ id: UUID) throws -> [TranscriptSegment] {
        try currentSegments(id).filter { $0.state != .retracted }.sorted { ($0.orderKey, $0.startMS, $0.id.uuidString) < ($1.orderKey, $1.startMS, $1.id.uuidString) }
    }
    /// Internal record-merge write: the caller owns the transaction and validates copied segments.
    private func insertCopiedSegment(_ segment: TranscriptSegment) throws {
        let key = [segment.sessionID.uuidString, segment.id.uuidString]
        let payload = try JSONCodec.string(segment)
        try db.execute("INSERT INTO revisions(session_id,segment_id,revision,payload) VALUES(?,?,?,?)", key + [String(segment.revision), payload])
        try db.execute("INSERT INTO segments(session_id,id,revision,payload) VALUES(?,?,?,?) ON CONFLICT(session_id,id) DO UPDATE SET revision=excluded.revision,payload=excluded.payload", key + [String(segment.revision), payload])
        try event(sessionID: segment.sessionID, kind: "transcript.upsert", entityID: segment.id.uuidString, revision: segment.revision, payload: payload)
    }
}

public struct AudioCompressionResult: Sendable {
    public let bytesBefore: Int64
    public let bytesAfter: Int64
    public let maintenancePending: Bool
    public var didCompress: Bool { bytesAfter < bytesBefore }
}

extension RecorderStore {
    public func compressAudio(sessionID: UUID) throws -> AudioCompressionResult {
        try compressAudio(sessionID: sessionID, beforeCommit: nil)
    }

    func compressAudio(sessionID id: UUID, beforeCommit: (() throws -> Void)?) throws -> AudioCompressionResult {
        try locked {
            let record = try session(id)
            guard record.captureState == .ended, !record.isTrashed else {
                throw RecorderError.invalid("종료된 녹음만 압축할 수 있습니다.")
            }
            try finishAudioCompression(id)
            _ = try recoverPendingAudio(in: id)
            let chunks = try allChunks(id)
            let total = chunks.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
            let candidates = chunks.filter(\.isAudioCompressionCandidate)
            guard !candidates.isEmpty else {
                return AudioCompressionResult(bytesBefore: total, bytesAfter: total, maintenancePending: false)
            }
            let directory = try checkedAudioDirectory(id)
            let staging = directory.appendingPathComponent(".opus-conversion", isDirectory: true)
            let manager = FileManager.default
            try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try DurableFile.syncDirectory(directory)

            var replacements: [AudioChunk] = []
            var savings: Int64 = 0
            do {
                for old in candidates {
                    if let new = try stageOpus(old, in: staging, audioDirectory: directory) {
                        replacements.append(new)
                        savings += Int64(old.byteCount - new.byteCount)
                    }
                }
                guard !replacements.isEmpty else {
                    try manager.removeItem(at: staging)
                    return AudioCompressionResult(bytesBefore: total, bytesAfter: total, maintenancePending: false)
                }
                try DurableFile.atomic(JSONCodec.encode(replacements), to: staging.appendingPathComponent("journal.json"))
                for chunk in replacements {
                    let destination = root.appendingPathComponent(chunk.relativePath)
                    try manager.moveItem(at: staging.appendingPathComponent(destination.lastPathComponent), to: destination)
                }
                try DurableFile.syncDirectory(directory)
                try db.transaction {
                    for chunk in replacements {
                        try db.execute("UPDATE chunks SET payload=? WHERE id=?", [try JSONCodec.string(chunk), chunk.id.uuidString])
                    }
                    try event(sessionID: id, kind: "audio.compressed", entityID: id.uuidString,
                              payload: JSONCodec.string(["chunks": Int64(replacements.count), "bytesSaved": savings]))
                    try beforeCommit?()
                }
            } catch {
                try? finishAudioCompression(id)
                throw error
            }

            do {
                try finishAudioCompression(id)
                return AudioCompressionResult(bytesBefore: total, bytesAfter: total - savings, maintenancePending: false)
            } catch {
                // The committed CAF files remain authoritative. Keep the journal for the next open.
                return AudioCompressionResult(bytesBefore: total, bytesAfter: total - savings, maintenancePending: true)
            }
        }
    }

    /// Completes or rolls back interrupted conversions before the library is opened for playback.
    public func recoverAudioCompressions() {
        locked {
            guard let sessions = try? listSessions(includeTrashed: true) else { return }
            for record in sessions { try? finishAudioCompression(record.id) }
        }
    }

    private func checkedAudioDirectory(_ id: UUID) throws -> URL {
        let directory = audioDirectory(id)
        let base = root.resolvingSymlinksInPath()
        let expected = base.appendingPathComponent("sessions/\(id.uuidString)/audio", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == expected.path,
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw RecorderError.invalid("음원 저장 경로를 확인할 수 없습니다.")
        }
        return directory
    }

    private func stageOpus(_ old: AudioChunk, in staging: URL, audioDirectory: URL) throws -> AudioChunk? {
        let manager = FileManager.default
        let name = "\(old.id.uuidString).caf"
        let output = staging.appendingPathComponent(name)
        let destination = audioDirectory.appendingPathComponent(name)
        guard !manager.fileExists(atPath: destination.path) else { throw RecorderError.conflict("Opus destination exists") }
        let source = try sourceAudioURL(old)
        let pcm = try old.verifiedWave(at: source)
        try OpusCAF.encode(pcm, to: output)
        let data = try Data(contentsOf: output, options: .mappedIfSafe)
        guard data.count < old.byteCount else { return nil }
        let replacement = old.replacingFile(with: .caf, data: data)
        try OpusCAF.validate(output, chunk: replacement)
        try syncOpusFile(output)
        return replacement
    }

    private func syncOpusFile(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func finishAudioCompression(_ id: UUID) throws {
        let manager = FileManager.default
        let staging = audioDirectory(id).appendingPathComponent(".opus-conversion", isDirectory: true)
        guard manager.fileExists(atPath: staging.path) else { return }
        let directory = try checkedAudioDirectory(id)
        guard staging.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().appendingPathComponent(".opus-conversion").path,
              try staging.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw RecorderError.invalid("Opus staging directory")
        }
        let journal = staging.appendingPathComponent("journal.json")
        if manager.fileExists(atPath: journal.path) {
            let replacements = try JSONCodec.decode([AudioChunk].self, from: Data(contentsOf: journal))
            let registered = try allChunks(id)
            let current = Dictionary(registered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard current.count == registered.count, !replacements.isEmpty,
                  Set(replacements.map(\.id)).count == replacements.count,
                  replacements.allSatisfy({ $0.sessionID == id && $0.storageFormat == .caf && current[$0.id] != nil }) else {
                throw RecorderError.invalid("Opus conversion journal")
            }
            if replacements.allSatisfy({ current[$0.id]?.storageFormat == .wav }) {
                // SQLite rolled back. The WAV files and their original descriptors are still in place.
                for chunk in replacements {
                    let url = root.appendingPathComponent(chunk.relativePath)
                    if manager.fileExists(atPath: url.path) {
                        try chunk.validateAudio(at: sourceAudioURL(chunk))
                        try manager.removeItem(at: url)
                    }
                }
            } else {
                guard replacements.allSatisfy({ current[$0.id]?.relativePath == $0.relativePath && current[$0.id]?.sha256 == $0.sha256 }) else {
                    throw RecorderError.conflict("Incomplete Opus database replacement")
                }
                for chunk in replacements { try chunk.validateAudio(at: sourceAudioURL(chunk)) }
                // Publish the new manifest before removing any audio referenced by the previous one.
                _ = try exportSnapshot(id, keepPrevious: false)
                for chunk in replacements {
                    let url = root.appendingPathComponent(chunk.relativePath)
                    try DurableFile.atomic(JSONCodec.encode(chunk), to: url.deletingPathExtension().appendingPathExtension("chunk.json"))
                    let wav = url.deletingPathExtension().appendingPathExtension("wav")
                    if manager.fileExists(atPath: wav.path) { try manager.removeItem(at: wav) }
                }
            }
        }
        try DurableFile.syncDirectory(directory)
        try manager.removeItem(at: staging)
        try DurableFile.syncDirectory(directory)
    }
}
