import XCTest
@testable import RecorderCore

final class OriginPreservationTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("origin-tests-\(UUID())") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private let firstDate = Date(timeIntervalSince1970: 1_793_145_600.123456)
    private func recording(_ store: RecorderStore, date: Date?, title: String = "합성 기록", revision: Int = 3) throws -> Snapshot {
        let session = try store.createSession(title: title)
        let run = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: run, deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: date)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
            samples: Array(repeating: 17, count: 16_000), recordedAt: date)
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: revision,
            orderKey: 0, startMS: 125, endMS: 900, text: title, state: .final))
        try store.transition(session.id, to: .ended, atMS: 1_000)
        return try store.snapshot(session.id)
    }
    private func encodedSessionFiles(_ snapshot: Snapshot) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for audio in snapshot.audio {
            let url = root.appendingPathComponent(audio.relativePath)
            files[audio.relativePath] = try Data(contentsOf: url)
            let intent = url.deletingPathExtension().appendingPathExtension("chunk.json")
            files[intent.path] = try Data(contentsOf: intent)
        }
        return files
    }
    private func removeSources(_ sessionID: UUID, database: Database) throws {
        for table in ["chunks", "segments", "revisions"] {
            for row in try database.rows("SELECT rowid,payload FROM \(table) WHERE session_id=?", [sessionID.uuidString]) {
                var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(row[1].utf8)) as? [String: Any])
                value.removeValue(forKey: "source")
                let json = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
                try database.execute("UPDATE \(table) SET payload=? WHERE rowid=?", [json, row[0]])
            }
        }
    }

    func testReverseDayMergeAndRepeatedMergePreserveRootIDsCoordinatesClockBytesAndRevision() throws {
        let store = try RecorderStore(root: root)
        let first = try recording(store, date: firstDate, title: "첫 날", revision: 7)
        let second = try recording(store, date: firstDate.addingTimeInterval(86_400), title: "둘째 날")
        let originalFiles = try encodedSessionFiles(first).merging(encodedSessionFiles(second)) { old, _ in old }
        let merged = try store.mergeSessions([second.session.id, first.session.id], title: "날짜 역순")
        let value = try store.snapshot(merged.id)
        XCTAssertEqual(value.audio.map(\.source), [second.audio[0].source, first.audio[0].source])
        XCTAssertEqual(value.segments.map(\.source), [second.segments[0].source, first.segments[0].source])
        XCTAssertEqual(value.audio.map(\.sessionStartMS), [0, 1_000])
        XCTAssertEqual(value.segments.map(\.startMS), [125, 1_125])
        XCTAssertEqual(value.segments[1].source?.revision, 7)
        XCTAssertEqual(value.segments[1].revision, 1)
        XCTAssertNotEqual(value.audio[1].id, first.audio[0].id)
        XCTAssertNotEqual(value.audio[1].captureRunID, first.audio[0].captureRunID)
        XCTAssertEqual(value.audio[1].source?.sampleStart, 0)
        XCTAssertEqual(try XCTUnwrap(value.audio[1].source?.recordedAtUnixSeconds), firstDate.timeIntervalSince1970, accuracy: 0.000001)
        let nested = try store.mergeSessions([first.session.id, merged.id], title: "재합치기")
        let again = try store.snapshot(nested.id)
        XCTAssertEqual(again.audio.map(\.source), [first.audio[0].source, second.audio[0].source, first.audio[0].source])
        XCTAssertEqual(again.segments.map(\.source), [first.segments[0].source, second.segments[0].source, first.segments[0].source])
        for (path, bytes) in originalFiles {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        let afterFirst = try store.snapshot(first.session.id), afterSecond = try store.snapshot(second.session.id)
        XCTAssertEqual(afterFirst.audio, first.audio); XCTAssertEqual(afterFirst.segments, first.segments)
        XCTAssertEqual(afterFirst.events, first.events); XCTAssertEqual(afterSecond.events, second.events)
        for chunk in again.audio {
            let original = chunk.source?.sessionID == first.session.id ? first.audio[0] : second.audio[0]
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(chunk.relativePath)),
                           try Data(contentsOf: root.appendingPathComponent(original.relativePath)))
        }
    }

    func testPauseAndReopenKeepOriginalClockAndRunCoordinates() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "정지와 이어 녹음")
        let run = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: run, deviceID: "fixture", sampleRate: 44_100, offsetMS: 0, wallClockStart: firstDate)
        let first = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
            samples: Array(repeating: 1, count: 44_101), sampleRate: 44_100, recordedAt: firstDate)
        let secondDate = firstDate.addingTimeInterval(Double(44_101) / 44_100)
        let second = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 44_101, sessionStartMS: 1_000,
            samples: Array(repeating: 2, count: 44_100), sampleRate: 44_100, recordedAt: secondDate)
        try store.transition(session.id, to: .paused, atMS: 2_000)
        try store.transition(session.id, to: .recording, atMS: 6_000)
        let resumedRun = UUID(), resumedDate = firstDate.addingTimeInterval(20)
        try store.recordCaptureRun(sessionID: session.id, runID: resumedRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 6_000, wallClockStart: resumedDate)
        let resumed = try store.appendAudio(sessionID: session.id, captureRunID: resumedRun, sampleStart: 0, sessionStartMS: 6_000,
            samples: Array(repeating: 3, count: 16_000), recordedAt: resumedDate)
        try store.transition(session.id, to: .ended, atMS: 7_000)
        try store.reopenSession(session.id, atMS: 20_000)
        let finalRun = UUID(), finalDate = firstDate.addingTimeInterval(86_400)
        try store.recordCaptureRun(sessionID: session.id, runID: finalRun, deviceID: "fixture", sampleRate: 16_000, offsetMS: 20_000, wallClockStart: finalDate)
        let final = try store.appendAudio(sessionID: session.id, captureRunID: finalRun, sampleStart: 0, sessionStartMS: 20_000,
            samples: Array(repeating: 4, count: 16_000), recordedAt: finalDate)
        try store.transition(session.id, to: .ended, atMS: 21_000)
        let value = try store.snapshot(session.id)
        XCTAssertEqual(value.audio, try JSONCodec.decode([AudioChunk].self, from: JSONCodec.encode([first, second, resumed, final])))
        XCTAssertEqual(value.audio.map { $0.source?.captureRunID }, [run, run, resumedRun, finalRun])
        XCTAssertEqual(value.audio.map { $0.source?.sampleStart }, [0, 44_101, 0, 0])
        XCTAssertEqual(value.audio.map { $0.source?.sessionStartMS }, [0, 1_000, 6_000, 20_000])
        XCTAssertEqual(try XCTUnwrap(second.source?.recordedAtUnixSeconds), secondDate.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertNil(value.timeContext.date(atMS: 4_000))
        XCTAssertEqual(final.source?.recordedAtUnixSeconds, finalDate.timeIntervalSince1970)
    }

    func testUnknownClockRemainsUnknownAcrossMergeExportAndReopen() throws {
        let store = try RecorderStore(root: root)
        let unknown = try recording(store, date: nil, title: "시각 미확인")
        let known = try recording(store, date: firstDate)
        let merged = try store.mergeSessions([known.session.id, unknown.session.id], title: "경계")
        let value = try store.snapshot(merged.id)
        XCTAssertNil(value.audio[1].source?.recordedAtUnixSeconds)
        XCTAssertNil(value.segments[1].source?.recordedAtUnixSeconds)
        XCTAssertNil(value.timeContext.date(atMS: 1_125))
        let pointerURL = try store.exportSnapshot(merged.id)
        let pointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        let url = pointerURL.deletingLastPathComponent().appendingPathComponent(pointer.directory).appendingPathComponent("source-origins.json")
        let data = try Data(contentsOf: url)
        XCTAssertEqual(pointer.sha256["source-origins.json"], WaveFile.sha256(data))
        let origins = try JSONCodec.decode(RecordingSourceManifest.self, from: data)
        XCTAssertEqual(origins.audio[1].source?.sessionID, unknown.session.id)
        XCTAssertNil(origins.audio[1].source?.recordedAtUnixSeconds)
        XCTAssertEqual(origins.segments[1].source?.segmentID, unknown.segments[0].id)
        try store.reopenSession(merged.id, atMS: 2_000)
        XCTAssertEqual(try store.snapshot(merged.id).audio, value.audio)
    }

    func testLegacyPayloadDecodeAndEventOnlyMergeRecoverUniqueRootRevision() throws {
        let store = try RecorderStore(root: root)
        let first = try recording(store, date: firstDate, title: "옛 첫 기록", revision: 5)
        let second = try recording(store, date: nil, title: "옛 다른 기록")
        let merged = try store.mergeSessions([second.session.id, first.session.id], title: "옛 합친 기록")
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        for id in [first.session.id, second.session.id, merged.id] { try removeSources(id, database: db) }
        let legacy = try store.snapshot(merged.id)
        XCTAssertTrue(legacy.audio.allSatisfy { $0.source == nil })
        XCTAssertTrue(legacy.segments.allSatisfy { $0.source == nil })
        let decoded = try JSONCodec.decode(Snapshot.self, from: JSONCodec.encode(legacy))
        XCTAssertEqual(decoded.audio, legacy.audio)
        let again = try store.snapshot(store.mergeSessions([merged.id, first.session.id], title: "원본 역추적").id)
        XCTAssertEqual(again.audio[1].source?.sessionID, first.session.id)
        XCTAssertEqual(again.audio[1].source?.chunkID, first.audio[0].id)
        XCTAssertEqual(again.audio[1].source?.captureRunID, first.audio[0].captureRunID)
        XCTAssertEqual(again.audio[1].source?.sessionStartMS, 0)
        XCTAssertEqual(again.segments[1].source?.segmentID, first.segments[0].id)
        XCTAssertEqual(again.segments[1].source?.revision, 5)
        XCTAssertEqual(again.segments[1].source?.startMS, 125)
        XCTAssertEqual(try XCTUnwrap(again.audio[1].source?.recordedAtUnixSeconds), firstDate.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertNil(again.audio[0].source?.recordedAtUnixSeconds)
    }

    func testExactRetryAfterLaterClockDoesNotInventOriginalTimestamp() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "늦은 앵커")
        let segment = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 0, startMS: 100, endMS: 900, text: "동일 재시도", state: .final)
        XCTAssertTrue(try store.applyTranscript(segment))
        XCTAssertNil(try store.snapshot(session.id).segments[0].source?.recordedAtUnixSeconds)
        try store.recordCaptureRun(sessionID: session.id, runID: UUID(), deviceID: "fixture", sampleRate: 16_000, offsetMS: 0, wallClockStart: firstDate)
        XCTAssertFalse(try store.applyTranscript(segment))
        XCTAssertNil(try store.snapshot(session.id).segments[0].source?.recordedAtUnixSeconds)
    }

    func testCopiedTranscriptOriginCannotBeReplacedInLaterRevision() throws {
        let store = try RecorderStore(root: root)
        let first = try recording(store, date: firstDate), second = try recording(store, date: nil)
        let merged = try store.snapshot(store.mergeSessions([first.session.id, second.session.id], title: "불변 원본").id)
        let old = merged.segments[0]
        let forged = TranscriptSourceReference(sessionID: UUID(), sourceRunID: UUID(), segmentID: UUID(), revision: 1,
            startMS: 0, endMS: 5, recordedAt: Date())
        let update = TranscriptSegment(id: old.id, sessionID: old.sessionID, sourceRunID: old.sourceRunID,
            revision: 2, orderKey: old.orderKey, startMS: old.startMS, endMS: old.endMS, text: "바뀐 문장", state: .final, source: forged)
        XCTAssertThrowsError(try store.applyTranscript(update))
        XCTAssertEqual(try store.snapshot(merged.session.id).segments, merged.segments)
        XCTAssertEqual(try store.snapshot(merged.session.id).events, merged.events)
    }

    func testTruncatedRecoveryPreservesOriginAndOnlyClaimsAvailableSamples() throws {
        var store: RecorderStore? = try RecorderStore(root: root)
        let session = try store!.createSession(title: "부분 복구"), run = UUID()
        XCTAssertThrowsError(try store!.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
            samples: Array(repeating: 5, count: 32_000), recordedAt: firstDate, fault: { point in
                if point == .afterPartialWrite { throw RecorderError.invalid("synthetic stop") }
            }))
        let directory = root.appendingPathComponent("sessions/\(session.id)/audio")
        let intentURL = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "json" })
        let intent = try JSONCodec.decode(AudioChunk.self, from: Data(contentsOf: intentURL))
        let partial = root.appendingPathComponent(intent.relativePath).appendingPathExtension("partial")
        let bytes = try Data(contentsOf: partial)
        try bytes.prefix(44 + 16_000 * 2).write(to: partial)
        store = nil
        store = try RecorderStore(root: root)
        XCTAssertEqual(try store!.recover().salvagedChunks, 1)
        let recovered = try XCTUnwrap(store!.snapshot(session.id).audio.first)
        XCTAssertEqual(recovered.source, intent.source)
        XCTAssertEqual(recovered.sampleCount, 16_000)
        XCTAssertEqual(recovered.source?.sampleStart, 0)
        XCTAssertEqual(recovered.source?.recordedAtUnixSeconds, firstDate.timeIntervalSince1970)
        XCTAssertEqual(try store!.sourceManifest(store!.snapshot(session.id)).audio[0].sampleCount, 16_000)
        XCTAssertEqual(try store!.recover().salvagedChunks, 0)
        XCTAssertEqual(try store!.snapshot(session.id).audio[0].source, intent.source)
    }

    func testMergeFailureRollsBackOriginMetadataAndRetainsEveryOriginalFile() throws {
        let store = try RecorderStore(root: root)
        let first = try recording(store, date: firstDate), second = try recording(store, date: nil)
        let before = try encodedSessionFiles(first).merging(encodedSessionFiles(second)) { old, _ in old }
        let outbox = try store.pendingEventCount()
        let dirs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sessions").path).sorted()
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try db.execute("CREATE TRIGGER fail_merge BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
        XCTAssertThrowsError(try store.mergeSessions([first.session.id, second.session.id], title: "실패 합치기"))
        XCTAssertEqual(try store.listSessions().count, 2)
        XCTAssertEqual(try store.pendingEventCount(), outbox)
        XCTAssertEqual(try store.snapshot(first.session.id).events, first.events)
        XCTAssertEqual(try store.snapshot(second.session.id).events, second.events)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sessions").path).sorted(), dirs)
        XCTAssertEqual(try encodedSessionFiles(first).merging(encodedSessionFiles(second)) { old, _ in old }, before)
    }
    func testNativeTranscriptRejectsMismatchedOriginAndInvalidClockBeforeWriting() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "잘못된 원본 메타데이터")
        let before = try store.snapshot(session.id)
        let source = TranscriptSourceReference(sessionID: session.id, sourceRunID: UUID(), segmentID: UUID(),
            revision: 99, startMS: 20, endMS: 30, recordedAt: firstDate)
        let segment = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 0, startMS: 0, endMS: 100, text: "불일치", state: .final, source: source)
        XCTAssertThrowsError(try store.applyTranscript(segment))
        XCTAssertThrowsError(try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 0, samples: Array(repeating: 0, count: 16_000), recordedAt: Date(timeIntervalSince1970: .infinity)))
        XCTAssertEqual(try store.snapshot(session.id).events, before.events)
        XCTAssertTrue(try store.snapshot(session.id).audio.isEmpty)
        XCTAssertTrue(try store.snapshot(session.id).segments.isEmpty)
    }

    func testLegacyMissingMappingStaysUnresolvedAndDoesNotClaimMergedIdentityAsRoot() throws {
        let store = try RecorderStore(root: root)
        let first = try recording(store, date: firstDate), second = try recording(store, date: nil)
        let merged = try store.mergeSessions([first.session.id, second.session.id], title: "유실된 원본 연결")
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try removeSources(merged.id, database: db)
        let events = try db.rows("SELECT seq,payload FROM events WHERE session_id=?", [merged.id.uuidString])
        for row in events {
            let event = try JSONCodec.decode(ChangeEvent.self, from: Data(row[1].utf8))
            if event.kind == "session.merged" {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(row[1].utf8)) as? [String: Any])
                object["payloadJSON"] = "{}"
                let payload = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
                try db.execute("UPDATE events SET payload=? WHERE session_id=? AND seq=?", [payload, merged.id.uuidString, row[0]])
            }
        }
        let next = try store.snapshot(store.mergeSessions([merged.id, first.session.id], title: "미확인 보존").id)
        XCTAssertNil(next.audio[0].source); XCTAssertNil(next.segments[0].source)
        XCTAssertNil(next.audio[1].source); XCTAssertNil(next.segments[1].source)
        XCTAssertEqual(next.audio[2].source?.sessionID, first.session.id)
    }

    func testLegacyFractionalSampleClockUsesOriginalSamplesWithoutMillisecondRounding() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "분수 샘플 경계"), run = UUID()
        try store.recordCaptureRun(sessionID: session.id, runID: run, deviceID: "fixture", sampleRate: 44_100,
            offsetMS: 0, wallClockStart: firstDate)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 0, sessionStartMS: 0,
            samples: Array(repeating: 0, count: 44_101), sampleRate: 44_100)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: run, sampleStart: 44_101, sessionStartMS: 1_000,
            samples: Array(repeating: 0, count: 44_100), sampleRate: 44_100)
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let db = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try removeSources(session.id, database: db)
        let manifest = try store.sourceManifest(store.snapshot(session.id))
        XCTAssertEqual(try XCTUnwrap(manifest.audio[1].source?.recordedAtUnixSeconds),
            firstDate.timeIntervalSince1970 + Double(44_101) / 44_100, accuracy: 0.000001)
        XCTAssertNotEqual(manifest.audio[1].source?.recordedAtUnixSeconds, firstDate.timeIntervalSince1970 + 1)
    }

    func testExportSeparatesPauseFreeElapsedLabelsFromUnchangedStoredCoordinates() throws {
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "표시 시간과 원본 좌표")
        let firstRun = UUID(), secondRun = UUID()
        _ = try store.appendAudio(sessionID: session.id, captureRunID: firstRun, sampleStart: 0,
            sessionStartMS: 0, samples: Array(repeating: 0, count: 16_000), recordedAt: firstDate)
        try store.transition(session.id, to: .paused, atMS: 1_000)
        try store.transition(session.id, to: .recording, atMS: 5_000)
        let resumedDate = firstDate.addingTimeInterval(86_400)
        try store.recordCaptureRun(sessionID: session.id, runID: secondRun, deviceID: "fixture", sampleRate: 16_000,
            offsetMS: 5_000, wallClockStart: resumedDate)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: secondRun, sampleStart: 0,
            sessionStartMS: 5_000, samples: Array(repeating: 0, count: 16_000), recordedAt: resumedDate)
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 0, startMS: 5_250, endMS: 5_750, text: "이어 녹음 문장", state: .final))
        _ = try store.addBookmark(sessionID: session.id, positionMS: 5_500)
        try store.transition(session.id, to: .ended, atMS: 6_000)
        let before = try store.snapshot(session.id)
        let pointerURL = try store.exportSnapshot(session.id)
        let pointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        let directory = pointerURL.deletingLastPathComponent().appendingPathComponent(pointer.directory)
        let markdown = try String(contentsOf: directory.appendingPathComponent("transcript.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("경과 00:00:01.250–00:00:01.750"))
        XCTAssertTrue(markdown.contains("기록 좌표 5250–5750ms"))
        XCTAssertTrue(markdown.contains("경과 00:00:01.500"))
        XCTAssertTrue(markdown.contains("기록 좌표 5500ms"))
        XCTAssertTrue(markdown.contains("기록 생성 UTC"))
        let exported = try JSONCodec.decode(Snapshot.self, from: Data(contentsOf: directory.appendingPathComponent("transcript.json")))
        XCTAssertEqual(exported.segments[0].startMS, 5_250)
        XCTAssertEqual(exported.segments[0].source?.startMS, 5_250)
        XCTAssertEqual(exported.bookmarks[0].positionMS, 5_500)
        XCTAssertEqual(try store.snapshot(session.id).events, before.events)
    }

}
