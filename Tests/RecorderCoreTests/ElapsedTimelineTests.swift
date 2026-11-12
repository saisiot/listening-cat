import XCTest
@testable import RecorderCore

final class ElapsedTimelineTests: XCTestCase {
    private let session = Session(title: "Synthetic elapsed projection")
    private func gap(_ start: Int64, _ end: Int64?, kind: String = "pause", certainty: String = "known", sessionID: UUID? = nil) -> Gap {
        Gap(id: UUID().uuidString, sessionID: sessionID ?? session.id, startMS: start, endMS: end,
            kind: kind, reason: "synthetic", certainty: certainty)
    }
    private func chunk(_ start: Int64, count: Int64 = 16_000, rate: Int = 16_000, integrity: String = "verified") -> AudioChunk {
        AudioChunk(id: UUID(), sessionID: session.id, captureRunID: UUID(), trackID: "microphone",
            sampleStart: 0, sampleCount: count, sampleRate: rate, channels: 1, sessionStartMS: start,
            relativePath: "unused", sha256: "unused", byteCount: 44, durableAt: Date(), integrity: integrity)
    }
    private func snapshot(audio: [AudioChunk] = [], gaps: [Gap] = [], end: Int64 = 0,
                          segments: [TranscriptSegment] = [], events: [ChangeEvent] = []) -> Snapshot {
        Snapshot(schemaVersion: 1, session: session, versionID: "synthetic",
            cursor: ChangeCursor(sessionID: session.id, generation: session.generation, sequence: 0),
            audio: audio, segments: segments, gaps: gaps, events: events,
            recordedDurationMS: 0, lastDurableEndMS: end, generatedAt: Date())
    }

    func testDefaultAndExplicitIncludingPausesPreserveOriginalCoordinates() {
        let source = snapshot(audio: [chunk(0), chunk(86_401_000)], gaps: [gap(1_000, 86_401_000)])
        let value = ElapsedTimeline(snapshot: source)
        XCTAssertEqual(value, ElapsedTimeline(snapshot: source, policy: .includingPauses))
        XCTAssertEqual(value.durationMS, 86_402_000)
        XCTAssertTrue(value.excludedRanges.isEmpty)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 86_401_250), 86_401_250)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 86_401_250), 86_401_250)
        XCTAssertEqual(value.elapsedMS(atSessionMS: -1), 0)
        XCTAssertEqual(value.sessionMS(atElapsedMS: Int64.max), Int64.max)
    }

    func testNextDayPauseCollapsesWithoutChangingOriginalAudioOrWallClockData() throws {
        var first = chunk(0), second = chunk(86_401_000)
        let date = Date(timeIntervalSince1970: 1_800_000_000.125)
        first.source = AudioSourceReference(sessionID: session.id, captureRunID: first.captureRunID,
            chunkID: first.id, sessionStartMS: first.sessionStartMS, sampleStart: first.sampleStart,
            sampleRate: first.sampleRate, recordedAt: date)
        // A corrected wall clock may move backwards; elapsed display still follows media offsets.
        second.source = AudioSourceReference(sessionID: session.id, captureRunID: second.captureRunID,
            chunkID: second.id, sessionStartMS: second.sessionStartMS, sampleStart: second.sampleStart,
            sampleRate: second.sampleRate, recordedAt: date.addingTimeInterval(-86_400))
        let source = snapshot(audio: [first, second], gaps: [gap(1_000, 86_401_000)])
        let bytes = try JSONCodec.encode(source)
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.rawDurationMS, 86_402_000)
        XCTAssertEqual(value.durationMS, 2_000)
        XCTAssertEqual(value.excludedRanges, [1_000..<86_401_000])
        XCTAssertEqual(value.elapsedMS(atSessionMS: 500), 500)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 20_000), 1_000)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 86_401_250), 1_250)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 999), 999)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 1_000), 86_401_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 1_250), 86_401_250)
        XCTAssertEqual(try JSONCodec.encode(source), bytes)
    }

    func testRepeatedOriginalSourceInMergedRecordKeepsEachPlaybackOccurrence() {
        let reference = AudioSourceReference(sessionID: UUID(), captureRunID: UUID(), chunkID: UUID(),
            sessionStartMS: 40_000, sampleStart: 320_000, sampleRate: 16_000,
            recordedAt: Date(timeIntervalSince1970: 1_800_000_000))
        var first = chunk(0), repeated = chunk(5_000)
        first.source = reference
        repeated.source = reference
        let source = snapshot(audio: [first, repeated], gaps: [gap(1_000, 5_000)])
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        let playback = PlaybackTimeline(snapshot: source)
        XCTAssertEqual(value.durationMS, 2_000)
        XCTAssertEqual(playback.location(atMS: value.sessionMS(atElapsedMS: 500))?.clipIndex, 0)
        XCTAssertEqual(playback.location(atMS: value.sessionMS(atElapsedMS: 1_000))?.clipIndex, 1)
        XCTAssertEqual(playback.location(atMS: value.sessionMS(atElapsedMS: 1_500))?.offsetMS, 500)
        XCTAssertNil(playback.location(atMS: value.sessionMS(atElapsedMS: 2_000)))
        XCTAssertEqual(source.audio.map(\.source), [reference, reference])
    }

    func testOpenPauseFreezesDisplayAsObservedClockAdvancesAndResumesAtSuccessor() {
        let paused = snapshot(audio: [chunk(0)], gaps: [gap(1_000, nil)])
        for observed in [Int64(1_000), 5_000, 86_400_000] {
            let value = ElapsedTimeline(snapshot: paused, observedEndMS: observed, policy: .excludingKnownPauses)
            XCTAssertEqual(value.durationMS, 1_000)
            XCTAssertEqual(value.elapsedMS(atSessionMS: observed), 1_000)
            XCTAssertEqual(value.sessionMS(atElapsedMS: 1_000), observed)
        }
        let resumed = snapshot(audio: [chunk(0), chunk(5_000)], gaps: [gap(1_000, 5_000)])
        let value = ElapsedTimeline(snapshot: resumed, observedEndMS: 6_250, policy: .excludingKnownPauses)
        XCTAssertEqual(value.durationMS, 2_250)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 6_250), 2_250)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 1_000), 5_000)
    }

    func testMissingDamagedInterruptedAndUncertainIntervalsRemainVisible() {
        let source = snapshot(gaps: [gap(1_000, 2_000, kind: "audio_missing"),
            gap(2_000, 3_000, kind: "audio_damaged"), gap(3_000, 4_000, kind: "interruption"),
            gap(4_000, 5_000, certainty: "unknown"), gap(5_000, 8_000)], end: 9_000)
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.excludedRanges, [5_000..<8_000])
        XCTAssertEqual(value.durationMS, 6_000)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 4_500), 4_500)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 5_000), 8_000)
    }

    func testOverlappingAndAdjacentPausesAreCountedOnlyOnce() {
        let source = snapshot(gaps: [gap(1_000, 4_000), gap(2_000, 5_000), gap(5_000, 6_000),
                                    gap(9_000, 10_000)], end: 12_000)
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.excludedRanges, [1_000..<6_000, 9_000..<10_000])
        XCTAssertEqual(value.durationMS, 6_000)
        for raw: Int64 in [0, 500, 6_000, 7_500, 10_000, 11_999, 12_000] {
            XCTAssertEqual(value.sessionMS(atElapsedMS: value.elapsedMS(atSessionMS: raw)), raw)
        }
    }

    func testConflictingPauseCannotHideAudioOrLossWarning() {
        let source = snapshot(audio: [chunk(2_000), chunk(6_000, integrity: "damaged")],
            gaps: [gap(0, 10_000), gap(4_000, 5_000, kind: "audio_missing")], end: 10_000)
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.excludedRanges, [0..<2_000, 3_000..<4_000, 5_000..<6_000, 7_000..<10_000])
        XCTAssertEqual(value.durationMS, 3_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 0), 2_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 1_000), 4_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 2_000), 6_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 3_000), 10_000)
    }

    func testMalformedAndForeignRangesDoNotOverflowOrChangeAnotherSession() {
        let source = snapshot(audio: [chunk(0, rate: 0), chunk(Int64.max - 10), chunk(0, count: Int64.max)],
            gaps: [gap(-1, 50), gap(20, 10), gap(0, 500, sessionID: UUID()), gap(1, Int64.max)], end: Int64.max)
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.rawDurationMS, Int64.max)
        XCTAssertEqual(value.excludedRanges, [1..<Int64.max])
        XCTAssertEqual(value.durationMS, 1)
        XCTAssertEqual(value.elapsedMS(atSessionMS: Int64.max), 1)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 1), Int64.max)
        XCTAssertEqual(value.sessionMS(atElapsedMS: -1), 0)
    }

    func testCachedProjectionAcceptsLiveGrowthAndInverseSaturatesWithoutOverflow() {
        let source = snapshot(audio: [chunk(0), chunk(5_000)], gaps: [gap(1_000, 5_000)])
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.durationMS, 2_000)
        XCTAssertEqual(value.elapsedMS(atSessionMS: 8_000), 4_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 4_000), 8_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: Int64.max), Int64.max)
        XCTAssertEqual(value.elapsedMS(atSessionMS: Int64.max), Int64.max - 4_000)
    }

    func testLegacyWithoutPauseMetadataRetainsTimelineAndTranscriptOnlyTail() {
        let text = TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(), revision: 1,
            orderKey: 0, startMS: 8_000, endMS: 12_000, text: "Synthetic legacy tail", state: .final)
        let source = snapshot(audio: [chunk(0)], segments: [text])
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.durationMS, 12_000)
        XCTAssertTrue(value.excludedRanges.isEmpty)
        XCTAssertEqual(value.elapsedMS(atSessionMS: text.startMS), 8_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 8_000), 8_000)
    }

    func testBookmarkOnlyTailContributesToDisplayDurationWithoutChangingMarkerPosition() throws {
        let bookmark = RecordingBookmark(sessionID: session.id, positionMS: 8_000, label: "Synthetic bookmark")
        let event = ChangeEvent(eventID: UUID(), sessionID: session.id, sequence: 1, kind: "bookmark.added",
            entityID: bookmark.id.uuidString, revision: 1,
            payloadJSON: String(decoding: try JSONCodec.encode(bookmark), as: UTF8.self), recordedAt: Date())
        let source = snapshot(audio: [chunk(0)], gaps: [gap(1_000, 5_000)], events: [event])
        let value = ElapsedTimeline(snapshot: source, policy: .excludingKnownPauses)
        XCTAssertEqual(value.rawDurationMS, 8_000)
        XCTAssertEqual(value.durationMS, 4_000)
        XCTAssertEqual(value.elapsedMS(atSessionMS: bookmark.positionMS), 4_000)
        XCTAssertEqual(value.sessionMS(atElapsedMS: 4_000), bookmark.positionMS)
        XCTAssertEqual(source.bookmarks.first?.positionMS, 8_000)
    }
}
