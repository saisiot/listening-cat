import XCTest
@testable import RecorderCore

final class StreamingTranscriptMapperTests: XCTestCase {
    func testPartialToTwoFinalRangesDoesNotDuplicateCommittedText() throws {
        let session = UUID(), run = UUID()
        let mapper = StreamingTranscriptMapper(sessionID: session, sourceRunID: run, sessionOffsetMS: 0)

        let partial = try mapper.apply(startMS: 0, endMS: 32, text: "hello world", isFinal: false)
        XCTAssertEqual(partial.count, 1)
        let firstFinal = try mapper.apply(startMS: 0, endMS: 23, text: "hello", isFinal: true)
        XCTAssertEqual(firstFinal.count, 1)
        XCTAssertEqual(firstFinal[0].id, partial[0].id)
        XCTAssertEqual(firstFinal[0].revision, 2)
        XCTAssertEqual(firstFinal[0].state, .final)

        let trailingPartial = try mapper.apply(startMS: 23, endMS: 32, text: "world", isFinal: false)
        XCTAssertEqual(trailingPartial.count, 1)
        XCTAssertNotEqual(trailingPartial[0].id, firstFinal[0].id)
        let secondFinal = try mapper.apply(startMS: 23, endMS: 32, text: "world", isFinal: true)
        XCTAssertEqual(secondFinal.count, 1)
        XCTAssertEqual(secondFinal[0].id, trailingPartial[0].id)
        XCTAssertEqual(secondFinal[0].state, .final)
        XCTAssertTrue(try mapper.apply(startMS: 23, endMS: 32, text: "world", isFinal: true).isEmpty)
    }

    func testFinalRangeRetractsOverlappingSupersededPartialHistory() throws {
        let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 0)
        let a = try mapper.apply(startMS: 0, endMS: 10, text: "old A", isFinal: false)[0]
        let b = try mapper.apply(startMS: 10, endMS: 20, text: "old B", isFinal: false)[0]

        let changes = try mapper.apply(startMS: 0, endMS: 20, text: "replacement", isFinal: true)
        XCTAssertEqual(changes.map(\.state), [.retracted, .final])
        XCTAssertEqual(changes.map(\.id), [b.id, a.id])
        XCTAssertEqual(changes.map(\.revision), [2, 2])
        XCTAssertEqual(changes.last?.text, "replacement")
    }

    func testContainedLatePartialIsIgnoredButExtensionPastFinalIsRejected() throws {
        let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 0)
        _ = try mapper.apply(startMS: 0, endMS: 2_000, text: "confirmed", isFinal: true)
        XCTAssertTrue(try mapper.apply(startMS: 500, endMS: 1_500, text: "late volatile", isFinal: false).isEmpty)
        XCTAssertThrowsError(try mapper.apply(startMS: 1_500, endMS: 2_500, text: "uncertain extension", isFinal: false))
    }

    func testFinalAfterRetractionReusesIdentityWithNextRevision() throws {
        let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 0)
        let original = try mapper.apply(startMS: 0, endMS: 10, text: "old", isFinal: false)[0]
        _ = try mapper.apply(startMS: 0, endMS: 15, text: "new partial", isFinal: false)
        let retracted = try mapper.apply(startMS: 10, endMS: 20, text: "overlapping", isFinal: false)
        XCTAssertEqual(retracted.first?.state, .retracted)
        XCTAssertEqual(retracted.first?.id, original.id)

        let final = try mapper.apply(startMS: 0, endMS: 15, text: "restored final", isFinal: true)
        XCTAssertEqual(final.last?.id, original.id)
        XCTAssertEqual(final.last?.revision, 4)
        XCTAssertEqual(final.last?.state, .final)
    }

    func testOverlappingFinalRangeIsRejectedWithoutSlicing() throws {
        let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 0)
        _ = try mapper.apply(startMS: 0, endMS: 23, text: "confirmed", isFinal: true)
        XCTAssertThrowsError(try mapper.apply(startMS: 10, endMS: 32, text: "new overlap", isFinal: true))
    }

    func testSessionOffsetStableIdentityAndSourceRunScope() throws {
        let session = UUID(), run = UUID()
        let first = StreamingTranscriptMapper(sessionID: session, sourceRunID: run, sessionOffsetMS: 5_000)
        let resumed = StreamingTranscriptMapper(sessionID: session, sourceRunID: run, sessionOffsetMS: 5_000)
        let a = try first.apply(startMS: 100, endMS: 200, text: "one", isFinal: false)[0]
        let b = try resumed.apply(startMS: 100, endMS: 200, text: "one", isFinal: false)[0]
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(a.startMS, 5_100)
        XCTAssertEqual(a.endMS, 5_200)
        XCTAssertEqual(a.orderKey, 5_100)

        let otherRun = StreamingTranscriptMapper(sessionID: session, sourceRunID: UUID(), sessionOffsetMS: 5_000)
        XCTAssertNotEqual(try otherRun.apply(startMS: 100, endMS: 200, text: "one", isFinal: false)[0].id, a.id)
    }

    func testInvalidAndOverflowingRangesAreRejected() {
        let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 10)
        XCTAssertThrowsError(try mapper.apply(startMS: -1, endMS: 0, text: "bad", isFinal: false))
        XCTAssertThrowsError(try mapper.apply(startMS: 2, endMS: 1, text: "bad", isFinal: false))
        XCTAssertThrowsError(try mapper.apply(startMS: Int64.max, endMS: Int64.max, text: "overflow", isFinal: false))
    }
}
