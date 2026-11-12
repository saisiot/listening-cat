import XCTest
@testable import RecorderCore

final class PlaybackTimelineTests: XCTestCase {
    private let session = Session(title: "Synthetic playback")
    private func chunk(start: Int64, count: Int64 = 32_000, rate: Int = 16_000, integrity: String = "verified") -> AudioChunk {
        AudioChunk(id: UUID(), sessionID: session.id, captureRunID: UUID(), trackID: "microphone",
                   sampleStart: 0, sampleCount: count, sampleRate: rate, channels: 1,
                   sessionStartMS: start, relativePath: "unused", sha256: "unused", byteCount: 44,
                   durableAt: Date(), integrity: integrity)
    }
    private func gap(start: Int64, end: Int64, kind: String) -> Gap {
        Gap(id: UUID().uuidString, sessionID: session.id, startMS: start, endMS: end,
            kind: kind, reason: "synthetic", certainty: "known")
    }
    private func timeline(_ chunks: [AudioChunk], gaps: [Gap] = [], segments: [TranscriptSegment] = [], end: Int64 = 0) -> PlaybackTimeline {
        PlaybackTimeline(snapshot: Snapshot(schemaVersion: 1, session: session, versionID: "test",
            cursor: ChangeCursor(sessionID: session.id, generation: session.generation, sequence: 0),
            audio: chunks, segments: segments, gaps: gaps, events: [], recordedDurationMS: 0,
            lastDurableEndMS: end, generatedAt: Date()))
    }

    func testContiguousChunksTailAndExactEnds() throws {
        let value = timeline([chunk(start: 4_000, count: 4_000), chunk(start: 0), chunk(start: 2_000)])
        XCTAssertEqual(value.durationMS, 4_250)
        XCTAssertEqual(value.location(atMS: -100)?.offsetMS, 0)
        XCTAssertEqual(value.location(atMS: 1_234)?.sessionMS, 1_234)
        XCTAssertEqual(value.location(atMS: 1_234)?.offsetMS, 1_234)
        XCTAssertEqual(value.location(atMS: 2_000)?.clipIndex, 1)
        XCTAssertEqual(value.location(atMS: 2_000)?.offsetMS, 0)
        XCTAssertEqual(value.location(atMS: 4_249)?.offsetMS, 249)
        XCTAssertNil(value.location(atMS: 4_250))
        XCTAssertNil(value.location(atMS: Int64.max))
    }

    func testPauseAndMissingAudioRetainSessionOffsets() throws {
        let value = timeline([chunk(start: 0), chunk(start: 5_000), chunk(start: 9_000)], gaps: [
            gap(start: 2_000, end: 5_000, kind: "pause"), gap(start: 7_000, end: 9_000, kind: "audio_missing")])
        let pause = try XCTUnwrap(value.location(atMS: 3_000))
        XCTAssertEqual(pause.sessionMS, 5_000)
        XCTAssertEqual(pause.offsetMS, 0)
        XCTAssertEqual(pause.skippedRange, 3_000..<5_000)
        XCTAssertEqual(pause.skippedKind, .pause)
        let missing = try XCTUnwrap(value.location(atMS: 8_000))
        XCTAssertEqual(missing.sessionMS, 9_000)
        XCTAssertEqual(missing.skippedKind, .missing)
        XCTAssertEqual(value.location(atMS: 10_234)?.offsetMS, 1_234)
        XCTAssertEqual(value.durationMS, 11_000)
    }

    func testOnlyFullyCoveredKnownPausesAreDeliberate() {
        let value = timeline([chunk(start: 8_000)], gaps: [gap(start: 2_000, end: 4_000, kind: "pause"),
            gap(start: 4_000, end: 6_000, kind: "pause")])
        XCTAssertEqual(value.gapKind(in: 3_000..<6_000), .pause)
        XCTAssertEqual(value.gapKind(in: 3_000..<8_000), .missing)
        XCTAssertEqual(value.location(atMS: 0)?.skippedKind, .missing)
    }

    func testNon16KSampleRatesAndDamagedChunks() {
        let value = timeline([chunk(start: 0, count: 96_000, rate: 48_000),
                              chunk(start: 2_000, count: 88_200, rate: 44_100, integrity: "damaged"),
                              chunk(start: 4_000, count: 22_050, rate: 44_100)])
        XCTAssertEqual(value.durationMS, 4_500)
        XCTAssertEqual(value.excludedChunkCount, 1)
        XCTAssertEqual(value.location(atMS: 2_250)?.sessionMS, 4_000)
        XCTAssertEqual(value.location(atMS: 2_250)?.skippedKind, .missing)
    }

    func testMalformedMetadataCannotOverflowOrDivideByZero() {
        let value = timeline([chunk(start: 0, rate: 0), chunk(start: 0, count: Int64.max),
            chunk(start: Int64.max - 100), chunk(start: -1), chunk(start: 0, count: -1), chunk(start: 5_000)])
        XCTAssertEqual(value.excludedChunkCount, 5)
        XCTAssertEqual(value.clips.count, 1)
        XCTAssertEqual(value.durationMS, 7_000)
    }

    func testOverlapsAndNoAudioAreNotPlayable() {
        let overlap = timeline([chunk(start: 0), chunk(start: 1_000)])
        XCTAssertEqual(overlap.excludedChunkCount, 1)
        XCTAssertEqual(overlap.durationMS, 3_000)
        XCTAssertNil(overlap.location(atMS: 2_100))
        let empty = timeline([], gaps: [gap(start: 0, end: 3_000, kind: "audio_missing")])
        XCTAssertEqual(empty.durationMS, 3_000)
        XCTAssertNil(empty.location(atMS: 0))
    }

    func testTranscriptOnlyTailRemainsVisibleButHasNoPlaybackLocation() {
        let transcript = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 0, startMS: 8_000, endMS: 12_000, text: "Synthetic tail", state: .final)
        let retracted = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 1, startMS: 12_000, endMS: 99_000, text: "Retracted", state: .retracted)
        let value = timeline([chunk(start: 0)], segments: [transcript, retracted])
        XCTAssertEqual(value.durationMS, 12_000)
        XCTAssertNil(value.location(atMS: 8_000))
        XCTAssertNil(value.location(atMS: 12_000))
        XCTAssertNil(value.location(atMS: Int64.max))
    }
}
