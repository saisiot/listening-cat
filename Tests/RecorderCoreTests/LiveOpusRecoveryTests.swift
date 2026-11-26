import Foundation
import XCTest
@testable import RecorderCore

final class LiveOpusRecoveryTests: XCTestCase {
    private struct Interrupted: Error {}

    func testInvalidPreparedCAFRecoversVerifiedWAVExactlyOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-opus-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let samples = (0..<88_200).map { Int16(sin(Double($0) * 0.2) * 8_000) }
        let run = UUID()
        let id: UUID
        do {
            let store = try RecorderStore(root: root)
            id = try store.createSession(title: "Synthetic").id
            XCTAssertThrowsError(try store.appendAudio(sessionID: id, captureRunID: run, sampleStart: 0,
                sessionStartMS: 0, samples: samples, sampleRate: 44_100, format: .opus, fault: { point in
                    if point == .beforeRename { throw Interrupted() }
                })) { XCTAssertTrue($0 is Interrupted) }
        }
        let audio = root.appendingPathComponent("sessions/\(id.uuidString)/audio")
        let files = try FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: nil)
        let staged = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix(".pending.caf") })
        try Data("invalid CAF".utf8).write(to: staged)

        let reopened = try RecorderStore(root: root)
        XCTAssertEqual(try reopened.recoverInterruptedSessions().salvagedChunks, 1)
        XCTAssertFalse(try reopened.recoverPendingAudio(in: id).hasFindings)
        let snapshot = try reopened.snapshot(id)
        XCTAssertEqual(snapshot.audio.map(\.verifiedAudioFormat), [.wav])
        let chunk = try XCTUnwrap(snapshot.audio.first)
        XCTAssertEqual(chunk.sampleCount, 88_200)
        XCTAssertEqual(chunk.source?.captureRunID, run)
        let wav = try chunk.verifiedWave(at: root.appendingPathComponent(chunk.relativePath))
        XCTAssertEqual(wav.samples, samples)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.appendingPathComponent("\(chunk.id.uuidString).wav.partial").path))
    }

    func testUnsupportedOpusInputFallsBackToWAVWithoutLosingSamples() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-opus-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let id = try store.createSession(title: "Synthetic").id
        let samples = [Int16](repeating: 2_000, count: 24_000)
        let chunk = try store.appendAudio(sessionID: id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 0, samples: samples, sampleRate: 48_000, channels: 3, format: .opus)
        XCTAssertEqual(chunk.verifiedAudioFormat, .wav)
        XCTAssertEqual(try chunk.verifiedWave(at: root.appendingPathComponent(chunk.relativePath)).samples, samples)
    }
}
