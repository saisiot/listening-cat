import XCTest
@testable import RecorderCapture
@testable import RecorderCore

final class RecordingWriterTests: XCTestCase, @unchecked Sendable {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("capture-writer-\(UUID())") }
    override func tearDownWithError() throws { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
    func storeAndSession() throws -> (RecorderStore,Session) {
        let store = try RecorderStore(root: root)
        return (store,try store.createSession(title:"합성 파이프라인"))
    }
    func frame(position: Int, count: Int = 1024, rate: Double = 48_000) -> CapturedAudioFrame {
        CapturedAudioFrame(samples:[Float](repeating:0.25,count:count),sampleRate:rate,hostTimeSeconds:100 + Double(position)/rate)
    }
    func testNativeRateChunksTailAndTranscriptRangeSurviveStop() async throws {
        let (store,s) = try storeAndSession()
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100,capacity:256)
        let total = 120_000
        var position = 0
        while position < total {
            let count = min(1024,total-position)
            XCTAssertTrue(writer.offer(frame(position:position,count:count))); position += count
        }
        writer.receiveTranscript(LocalSpeechUpdate(startMS:0,endMS:2000,text:"안녕",isFinal:false))
        writer.receiveTranscript(LocalSpeechUpdate(startMS:0,endMS:2500,text:"안녕하세요",isFinal:true))
        try await writer.finishAudio(atMS:2500,to:.ended)
        try await writer.finishTranscription(processed:true)
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.audio.map(\.sampleCount),[96_000,24_000])
        XCTAssertEqual(value.recordedDurationMS,2500)
        XCTAssertEqual(value.segments.count,1)
        XCTAssertEqual(value.segments.first?.revision,2)
        XCTAssertEqual(value.session.transcriptionState,"processed")
        XCTAssertFalse(writer.offer(frame(position:total)))
    }
    func testBoundedIngressRejectsInsteadOfDroppingAcceptedFrames() async throws {
        let (store,s) = try storeAndSession()
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100,capacity:1)
        store.locked {
            XCTAssertTrue(writer.offer(frame(position:0)))
            XCTAssertFalse(writer.offer(frame(position:1024)))
        }
        try await writer.finishAudio(atMS:22,to:.interrupted)
        try await writer.finishTranscription(processed:false)
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.audio.reduce(0) { $0 + $1.sampleCount },1024)
        XCTAssertEqual(value.session.captureState,.interrupted)
    }
    func testTranscriptionFailureDoesNotStopPCMOrGetErasedByFinal() async throws {
        let (store,s) = try storeAndSession()
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100,capacity:128)
        for i in 0..<32 { XCTAssertTrue(writer.offer(frame(position:i*1024))) }
        writer.markTranscriptionFailed()
        writer.receiveTranscript(LocalSpeechUpdate(startMS:0,endMS:500,text:"이전 확정",isFinal:true))
        for i in 32..<64 { XCTAssertTrue(writer.offer(frame(position:i*1024))) }
        try await writer.finishAudio(atMS:1366,to:.ended)
        try await writer.finishTranscription(processed:true)
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.audio.reduce(0) { $0 + $1.sampleCount },65_536)
        XCTAssertEqual(value.session.transcriptionState,"failed")
        XCTAssertEqual(value.session.captureState,.ended)
    }
    func testPauseResumeUsesNewRunAndPreservesSessionOffset() async throws {
        let (store,s) = try storeAndSession()
        let a = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic-a",originHostSeconds:100)
        XCTAssertTrue(a.offer(frame(position:0,count:8000,rate:8000)))
        a.receiveTranscript(LocalSpeechUpdate(startMS:0,endMS:1000,text:"정지 전",isFinal:true))
        try await a.finishAudio(atMS:1000,to:.paused)
        try await a.finishTranscription(processed:true)
        XCTAssertEqual(try store.session(s.id).captureState, .paused)
        try store.transition(s.id,to:.recording,atMS:4000)
        let b = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic-b",originHostSeconds:100,minimumOffsetMS:4000)
        XCTAssertTrue(b.offer(CapturedAudioFrame(samples:[Float](repeating:0.2,count:8000),sampleRate:8000,hostTimeSeconds:104)))
        b.receiveTranscript(LocalSpeechUpdate(startMS:0,endMS:1000,text:"재개",isFinal:true))
        try await b.finishAudio(atMS:5000,to:.ended)
        try await b.finishTranscription(processed:true)
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.recordedDurationMS,2000)
        XCTAssertEqual(try store.listSessions().count, 1)
        XCTAssertEqual(value.session.id, s.id)
        XCTAssertEqual(value.session.captureState, .ended)
        XCTAssertEqual(value.audio.count, 2, "Both short tails must survive pause and finish")
        XCTAssertEqual(Set(value.audio.map(\.captureRunID)).count,2)
        XCTAssertEqual(value.segments.map(\.startMS), [0, 4000])
        XCTAssertEqual(value.segments.map(\.text), ["정지 전", "재개"])
        XCTAssertTrue(value.segments.allSatisfy { $0.sessionID == s.id })
        XCTAssertTrue(value.gaps.contains { $0.kind == "pause" && $0.startMS == 1000 && $0.endMS == 4000 })
    }
    func testEndedResumeAppendsAudioAndTranscriptUsingNewRuns() async throws {
        let (store,s) = try storeAndSession()
        let first = RecordingWriter(store: store, sessionID: s.id, deviceID: "synthetic-a", originHostSeconds: 100)
        XCTAssertTrue(first.offer(frame(position: 0, count: 8000, rate: 8000)))
        first.receiveTranscript(LocalSpeechUpdate(startMS: 0, endMS: 1000, text: "종료 전", isFinal: true))
        try await first.finishAudio(atMS: 1000, to: .ended)
        try await first.finishTranscription(processed: true)
        let original = try store.snapshot(s.id)
        XCTAssertNotNil(original.session.endedAt)
        try store.reopenSession(s.id, atMS: 4000)
        XCTAssertNil(try store.session(s.id).endedAt)
        let next = RecordingWriter(store: store, sessionID: s.id, deviceID: "synthetic-b", originHostSeconds: 100, minimumOffsetMS: 4000)
        XCTAssertTrue(next.offer(CapturedAudioFrame(samples: [Float](repeating: 0.2, count: 8000), sampleRate: 8000, hostTimeSeconds: 104)))
        next.receiveTranscript(LocalSpeechUpdate(startMS: 0, endMS: 1000, text: "종료 후 추가", isFinal: true))
        try await next.finishAudio(atMS: 5000, to: .ended)
        try await next.finishTranscription(processed: true)
        let result = try store.snapshot(s.id)
        XCTAssertEqual(try store.listSessions().count, 1)
        XCTAssertEqual(result.session.captureState, .ended)
        XCTAssertEqual(result.session.transcriptionState, "processed")
        XCTAssertEqual(result.recordedDurationMS, 2000)
        XCTAssertEqual(result.audio.first, original.audio.first)
        XCTAssertEqual(result.segments.first, original.segments.first)
        XCTAssertEqual(result.segments.map(\.text), ["종료 전", "종료 후 추가"])
        XCTAssertEqual(result.segments.map(\.startMS), [0, 4000])
        XCTAssertEqual(Set(result.audio.map(\.captureRunID)).count, 2)
        XCTAssertEqual(Set(result.segments.map(\.sourceRunID)).count, 2)
        XCTAssertEqual(result.gaps.count, 1)
        XCTAssertEqual(result.gaps.first?.kind, "pause")
        XCTAssertEqual(result.gaps.first?.startMS, 1000)
        XCTAssertEqual(result.gaps.first?.endMS, 4000)
    }
    func testClockDiscontinuityInterruptsAndMarksUnstoredInterval() async throws {
        let (store,s) = try storeAndSession()
        let failed = expectation(description:"clock discontinuity reported")
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100,onStorageFailure:{ _ in failed.fulfill() })
        XCTAssertTrue(writer.offer(frame(position:0)))
        XCTAssertTrue(writer.offer(frame(position:48_000)))
        await fulfillment(of:[failed],timeout:3)
        do { try await writer.finishAudio(atMS:1200,to:.ended); XCTFail("Failure must remain visible") } catch {}
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.session.captureState,.interrupted)
        XCTAssertTrue(value.gaps.contains { $0.kind == "audio_missing" })
    }
    func testInputFailureBeforeUserStopStillMarksInterruptedAndFlushesTail() async throws {
        let (store,s) = try storeAndSession()
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100)
        XCTAssertTrue(writer.offer(frame(position:0)))
        writer.markCaptureInterrupted()
        try await writer.finishAudio(atMS:22,to:.ended)
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.session.captureState,.interrupted)
        XCTAssertEqual(value.audio.reduce(0) { $0 + $1.sampleCount },1024)
    }
    func testFinalShortChunkWriteFailureLeavesInterruptedState() async throws {
        let (store,s) = try storeAndSession()
        let writer = RecordingWriter(store:store,sessionID:s.id,deviceID:"synthetic",originHostSeconds:100)
        XCTAssertTrue(writer.offer(frame(position:0)))
        _ = try await writer.exportCurrent() // queue barrier: frame accepted, short tail not yet saved
        let directory = root.appendingPathComponent("sessions/\(s.id)/audio")
        let moved = directory.appendingPathExtension("test-backup")
        try FileManager.default.moveItem(at:directory,to:moved)
        defer { try? FileManager.default.moveItem(at:moved,to:directory) }
        do { try await writer.finishAudio(atMS:22,to:.ended); XCTFail("Write failure must throw") } catch {}
        let value = try store.snapshot(s.id)
        XCTAssertEqual(value.session.captureState,.interrupted)
        XCTAssertEqual(value.recordedDurationMS,0)
        XCTAssertFalse(writer.offer(frame(position:1024)))
        XCTAssertTrue(value.gaps.contains { $0.kind == "audio_missing" })
    }
    func testTranscriptBatchRollsBackRetractionWhenReplacementIsInvalid() throws {
        let (store,s) = try storeAndSession(); let id = UUID(); let run = UUID()
        let partial = TranscriptSegment(id:id,sessionID:s.id,sourceRunID:run,revision:1,orderKey:0,startMS:0,endMS:500,text:"임시",state:.partial)
        _ = try store.applyTranscript(partial)
        let before = try store.snapshot(s.id)
        let retract = TranscriptSegment(id:id,sessionID:s.id,sourceRunID:run,revision:2,orderKey:0,startMS:0,endMS:500,text:"임시",state:.retracted)
        let invalid = TranscriptSegment(id:UUID(),sessionID:s.id,sourceRunID:run,revision:0,orderKey:0,startMS:0,endMS:500,text:"확정",state:.final)
        XCTAssertThrowsError(try store.applyTranscripts([retract,invalid]))
        let after = try store.snapshot(s.id)
        XCTAssertEqual(after.cursor,before.cursor)
        XCTAssertEqual(after.segments,before.segments)
        XCTAssertEqual(try store.transcriptHistory(sessionID:s.id,segmentID:id).count,1)
    }
}
