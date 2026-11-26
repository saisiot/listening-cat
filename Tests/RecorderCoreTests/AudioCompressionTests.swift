import AVFoundation
import XCTest
@testable import RecorderCore

final class AudioCompressionTests: XCTestCase {
    private func fixture() throws -> (URL, RecorderStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audio-compression-\(UUID())")
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, try RecorderStore(root: root))
    }

    private func append(_ store: RecorderStore, _ id: UUID, sampleRate: Int = 48_000,
                        frames: Int = 59_233, channels: Int = 1, startMS: Int64 = 0) throws -> AudioChunk {
        let signal = (0..<(frames * channels)).map { Int16(8_000 * sin(Double($0) * 0.2)) }
        return try store.appendAudio(sessionID: id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: startMS,
                                     samples: signal, sampleRate: sampleRate, channels: channels)
    }

    @MainActor func testConvertsEndedAudioKeepingOriginalTimelineAndPlayableMerge() async throws {
        let (root, store) = try fixture()
        let id = try store.createSession(title: "Synthetic").id
        let first = try append(store, id, sampleRate: 44_100, frames: 54_419, channels: 2)
        let second = try append(store, id, startMS: first.durationMS)
        // The tiny tail stays WAV when a CAF file would be larger.
        let tail = try append(store, id, frames: 120, startMS: first.durationMS + second.durationMS)
        let end = tail.sessionStartMS + tail.durationMS
        let segment = TranscriptSegment(id: UUID(), sessionID: id, sourceRunID: first.captureRunID,
                                        revision: 1, orderKey: 0, startMS: 1_000, endMS: 1_500,
                                        text: "합성 전사", state: .final)
        XCTAssertTrue(try store.applyTranscript(segment))
        try store.transition(id, to: .ended, atMS: end)
        try store.addBookmark(sessionID: id, positionMS: 1_250)
        let originalSnapshot = try store.snapshot(id)
        let pointerURL = try store.exportSnapshot(id)
        XCTAssertTrue(try store.compressedAudioSessionIDs().isEmpty)
        XCTAssertEqual(try store.recordingAudioFormats(), [id: .wav])
        let empty = try store.createSession(title: "No saved audio").id
        XCTAssertTrue(try store.recordingAudioFormats(sessionID: empty).isEmpty)
        try store.transition(empty, to: .ended, atMS: 0)
        let oldPointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        let result = try store.compressAudio(sessionID: id)
        XCTAssertTrue(result.didCompress)
        XCTAssertFalse(result.maintenancePending)
        let snapshot = try store.snapshot(id)
        XCTAssertEqual(snapshot.audio.map(\.id), [first.id, second.id, tail.id])
        XCTAssertEqual(snapshot.audio.map(\.sampleCount), [first.sampleCount, second.sampleCount, tail.sampleCount])
        XCTAssertEqual(snapshot.audio.map(\.sessionStartMS), [first.sessionStartMS, second.sessionStartMS, tail.sessionStartMS])
        XCTAssertEqual(snapshot.audio.map(\.storageFormat), [.caf, .caf, .wav])
        XCTAssertEqual(try store.compressedAudioSessionIDs(), [id])
        XCTAssertEqual(try store.recordingAudioFormats(sessionID: id), [id: .mixed])
        XCTAssertEqual(snapshot.segments, originalSnapshot.segments)
        XCTAssertEqual(snapshot.bookmarks, originalSnapshot.bookmarks)
        XCTAssertEqual(snapshot.recordedDurationMS, end)
        XCTAssertEqual(result.bytesAfter, Int64(snapshot.audio.map(\.byteCount).reduce(0, +)))

        for (source, compressed) in zip([first, second], snapshot.audio.prefix(2)) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(source.relativePath).path))
            let url = root.appendingPathComponent(compressed.relativePath)
            try compressed.validateAudio(at: url)
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            XCTAssertTrue(playable)
            XCTAssertEqual(duration.seconds, Double(source.sampleCount) / Double(source.sampleRate), accuracy: 0.000_022)
        }
        let newPointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        XCTAssertEqual(newPointer.cursor, snapshot.cursor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pointerURL.deletingLastPathComponent().appendingPathComponent(oldPointer.directory).path))
        XCTAssertFalse(try store.compressAudio(sessionID: id).didCompress)

        let another = try store.createSession(title: "Another").id
        let wav = try append(store, another)
        try store.transition(another, to: .ended, atMS: wav.durationMS)
        let merged = try store.mergeSessions([id, another], title: "Merged")
        let mergedAudio = try store.snapshot(merged.id).audio
        XCTAssertEqual(mergedAudio.map(\.storageFormat), [.caf, .caf, .wav, .wav])
        XCTAssertEqual(try store.compressedAudioSessionIDs(), [id, merged.id])
        for chunk in mergedAudio { try chunk.validateAudio(at: root.appendingPathComponent(chunk.relativePath)) }

        try store.reopenSession(id, atMS: end)
        let recovery = try store.recoverInterruptedSessions()
        XCTAssertEqual(recovery.damagedChunks, 0)
        XCTAssertEqual(try store.snapshot(id).audio.map(\.integrity), Array(repeating: "verified", count: 3))
    }

    func testRejectsActiveAndRolledBackConversionKeepsWAVAndPointer() throws {
        let (root, store) = try fixture()
        let id = try store.createSession(title: "Synthetic").id
        let original = try append(store, id)
        XCTAssertThrowsError(try store.compressAudio(sessionID: id))
        try store.transition(id, to: .ended, atMS: original.durationMS)
        let pointer = try store.exportSnapshot(id)
        let published = try Data(contentsOf: pointer)
        let originalChunks = try store.snapshot(id).audio
        let url = root.appendingPathComponent(original.relativePath)
        XCTAssertThrowsError(try store.compressAudio(sessionID: id, beforeCommit: { throw RecorderError.database("Injected rollback") }))
        XCTAssertEqual(try store.snapshot(id).audio, originalChunks)
        XCTAssertEqual(try Data(contentsOf: pointer), published)
        try original.validateAudio(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("caf").path))
        XCTAssertTrue(try store.compressAudio(sessionID: id).didCompress)
    }

    func testFailedSnapshotPublicationRetainsWAVAndResumesCleanupAfterReopening() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audio-compression-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let read = root.appendingPathComponent("read")
        let id: UUID
        let original: AudioChunk
        do {
            let store = try RecorderStore(root: root)
            id = try store.createSession(title: "Synthetic retry").id
            original = try append(store, id)
            try store.transition(id, to: .ended, atMS: original.durationMS)
            try Data().write(to: read)
            let result = try store.compressAudio(sessionID: id)
            XCTAssertTrue(result.didCompress)
            XCTAssertTrue(result.maintenancePending)
            XCTAssertEqual(try store.snapshot(id).audio.first?.storageFormat, .caf)
            try original.validateAudio(at: root.appendingPathComponent(original.relativePath))
        }
        try FileManager.default.removeItem(at: read)
        let reopened = try RecorderStore(root: root)
        reopened.recoverAudioCompressions()
        let compressed = try XCTUnwrap(reopened.snapshot(id).audio.first)
        try compressed.validateAudio(at: root.appendingPathComponent(compressed.relativePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(original.relativePath).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: read.appendingPathComponent("\(id.uuidString)/current.json").path))
    }
}
