import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

final class RecordingClockTests: XCTestCase {
    func testMonotonicMappingUsesFrameTimeInsteadOfPersistenceTime() throws {
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        let reference = RecordingClockReference(wallClock: epoch, hostSeconds: 100)
        XCTAssertEqual(try reference.date(forHostSeconds: 99.5), epoch.addingTimeInterval(-0.5))
        XCTAssertEqual(try reference.date(forHostSeconds: 101), epoch.addingTimeInterval(1))
        XCTAssertThrowsError(try reference.date(forHostSeconds: .nan))
        XCTAssertThrowsError(try RecordingClockReference(wallClock: epoch, hostSeconds: .infinity).date(forHostSeconds: 1))
    }
    func testWriterPersistsFirstFrameAnchorAtClampedOffsetAndReopenUsesNewDate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clock-writer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 시각")
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
            originHostSeconds: 100, minimumOffsetMS: 1_000,
            clockReference: RecordingClockReference(wallClock: epoch, hostSeconds: 100),
            onStorageFailure: { XCTFail($0) })
        XCTAssertTrue(writer.offer(CapturedAudioFrame(samples: [Float](repeating: 0, count: 4_000),
            sampleRate: 16_000, hostTimeSeconds: 100.25)))
        try await writer.finishAudio(atMS: 1_250, to: .ended)
        let context = try store.timeContext(sessionID: session.id)
        let original = try XCTUnwrap(store.snapshot(session.id).audio.first)
        XCTAssertEqual(original.source?.sessionID, session.id)
        XCTAssertEqual(original.source?.chunkID, original.id)
        XCTAssertEqual(original.source?.sampleStart, 0)
        XCTAssertEqual(original.source?.recordedAtUnixSeconds, epoch.timeIntervalSince1970 + 0.25)
        XCTAssertEqual(context.date(atMS: 1_000), epoch.addingTimeInterval(0.25))
        XCTAssertEqual(try XCTUnwrap(context.date(atMS: 1_100)).timeIntervalSince1970, epoch.timeIntervalSince1970 + 0.35, accuracy: 0.000_001)
        XCTAssertNil(context.date(atMS: 100), "No invented timestamp before the first captured frame")
        try store.reopenSession(session.id, atMS: 2_000)
        let tomorrow = epoch.addingTimeInterval(86_400)
        let second = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
            originHostSeconds: 200, minimumOffsetMS: 2_000,
            clockReference: RecordingClockReference(wallClock: tomorrow, hostSeconds: 200),
            onStorageFailure: { XCTFail($0) })
        XCTAssertTrue(second.offer(CapturedAudioFrame(samples: [Float](repeating: 0, count: 4_000),
            sampleRate: 16_000, hostTimeSeconds: 200)))
        try await second.finishAudio(atMS: 2_250, to: .ended)
        let reopened = try store.timeContext(sessionID: session.id)
        XCTAssertEqual(reopened.date(atMS: 2_000), tomorrow)
        XCTAssertEqual(reopened.date(atMS: 1_000), epoch.addingTimeInterval(0.25))
        let resumed = try store.snapshot(session.id)
        XCTAssertEqual(resumed.audio.first, original)
        XCTAssertEqual(resumed.audio.last?.source?.recordedAtUnixSeconds, tomorrow.timeIntervalSince1970)
        XCTAssertEqual(ElapsedTimeline(snapshot: resumed, policy: .excludingKnownPauses).durationMS, 1_500)
    }

    func testWriterPreservesSubMillisecondAudioOriginAndTranscriptRevisionTimes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("precise-origin-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "합성 44.1kHz 시각")
        let epoch = Date(timeIntervalSince1970: 1_700_000_000.125)
        let firstHost = 100.0 + 1.0 / 44_100
        let writer = RecordingWriter(store: store, sessionID: session.id, deviceID: "synthetic",
            originHostSeconds: 100, capacity: 128,
            clockReference: RecordingClockReference(wallClock: epoch, hostSeconds: 100),
            onStorageFailure: { XCTFail($0) }, onTranscriptFailure: { XCTFail($0) })
        var position = 0
        let count = 88_201
        while position < count {
            let frames = min(4_000, count - position)
            XCTAssertTrue(writer.offer(CapturedAudioFrame(samples: [Float](repeating: 0, count: frames),
                sampleRate: 44_100, hostTimeSeconds: firstHost + Double(position) / 44_100)))
            position += frames
        }
        writer.receiveTranscript(LocalSpeechUpdate(startMS: 250, endMS: 1_000, text: "임시", isFinal: false))
        writer.receiveTranscript(LocalSpeechUpdate(startMS: 250, endMS: 2_000, text: "확정", isFinal: true))
        try await writer.finishAudio(atMS: 2_001, to: .ended)
        try await writer.finishTranscription(processed: true)
        let snapshot = try store.snapshot(session.id)
        XCTAssertEqual(snapshot.audio.map(\.sampleCount), [88_200, 1])
        XCTAssertEqual(snapshot.audio.map { $0.source?.sampleStart }, [0, 88_200])
        XCTAssertEqual(snapshot.audio.map { $0.source?.sampleRate }, [44_100, 44_100])
        let firstTime = try XCTUnwrap(snapshot.audio.first?.source?.recordedAtUnixSeconds)
        XCTAssertEqual(firstTime, epoch.timeIntervalSince1970 + 1.0 / 44_100, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(snapshot.audio.last?.source?.recordedAtUnixSeconds), firstTime + 2, accuracy: 0.000_001)
        let segment = try XCTUnwrap(snapshot.segments.first)
        XCTAssertEqual(segment.source?.segmentID, segment.id)
        XCTAssertEqual(segment.source?.sourceRunID, segment.sourceRunID)
        XCTAssertEqual(segment.source?.revision, 2)
        XCTAssertEqual(segment.source?.startMS, 250)
        XCTAssertEqual(try XCTUnwrap(segment.source?.recordedAtUnixSeconds), firstTime + 0.25, accuracy: 0.000_001)
        XCTAssertGreaterThan(abs(snapshot.audio[0].durableAt.timeIntervalSince1970 - firstTime), 1_000,
            "File persistence must never become the original recording time")
    }
}
