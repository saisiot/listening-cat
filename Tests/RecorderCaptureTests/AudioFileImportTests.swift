import Foundation
import XCTest
import RecorderCore
@testable import RecorderCapture

final class AudioFileImportTests: XCTestCase, @unchecked Sendable {
    func testAppleImportRecordsItsEngineWithoutWhisperModelMetadata() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
            companyID: "", projectID: "", onUpdate: { _ in }, model: .turboQ8, engine: .appleSpeech,
            transcribe: { _, result, progress in
                result(.init(startMS: 0, endMS: 300, text: "Apple 합성 결과", isFinal: true))
                progress(1)
            })
        let snapshot = try fixture.store.snapshot(id)
        let events = snapshot.events.filter { $0.kind == "transcription.model" }
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertTrue(event.payloadJSON.contains("apple-speech-analyzer"))
        XCTAssertTrue(event.payloadJSON.contains("ko-KR"))
        XCTAssertFalse(event.payloadJSON.contains(WhisperModel.turboQ8.sha256))
        XCTAssertEqual(snapshot.session.transcriptionState, "processed")
        XCTAssertEqual(snapshot.segments.map(\.text), ["Apple 합성 결과"])
    }
    func testImportPreservesOriginalStereoAudioAndExportsFinalTranscript() async throws {
        let fixture = try makeFixture(channels: 2, seconds: 6)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let updates = ImportUpdateCollector()
        let id = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
            companyID: "", projectID: "", onUpdate: { updates.append($0) }, transcribe: { url, result, progress in
                XCTAssertEqual(try Data(contentsOf: url), fixture.bytes)
                result(.init(startMS: 0, endMS: 1_000, text: "합성", isFinal: false))
                progress(0.5)
                result(.init(startMS: 0, endMS: 1_000, text: "합성 전사", isFinal: true))
                progress(1)
            })
        let snapshot = try fixture.store.snapshot(id)
        XCTAssertEqual(snapshot.session.title, "합성 오디오")
        XCTAssertEqual(snapshot.session.captureState, .ended)
        XCTAssertEqual(snapshot.session.transcriptionState, "processed")
        XCTAssertEqual(snapshot.recordedDurationMS, 6_000)
        XCTAssertEqual(snapshot.audio.count, 2)
        XCTAssertTrue(snapshot.audio.allSatisfy { $0.channels == 2 && $0.sampleRate == 16_000 })
        XCTAssertTrue(snapshot.audio.allSatisfy { $0.source?.recordedAtUnixSeconds == nil })
        XCTAssertEqual(snapshot.segments.map(\.text), ["합성 전사"])
        XCTAssertTrue(snapshot.segments.allSatisfy { $0.source?.recordedAtUnixSeconds == nil })
        let saved = fixture.store.root.appendingPathComponent("sessions/\(id.uuidString)/imported/source.wav")
        XCTAssertEqual(try Data(contentsOf: saved), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.bytes)
        let pcm = try snapshot.audio.flatMap { try WaveFile.decode(Data(contentsOf: fixture.store.root.appendingPathComponent($0.relativePath))).samples }
        XCTAssertEqual(pcm, try WaveFile.decode(fixture.bytes).samples)
        let values = updates.values
        XCTAssertEqual(values.last?.stage, .completed)
        XCTAssertEqual(values.last?.fraction, 1)
        XCTAssertTrue(values.filter { $0.stage == .transcribing }.allSatisfy { $0.fraction < 1 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.store.root.appendingPathComponent("read/\(id.uuidString)/current.json").path))
    }

    func testSpeechFailurePreservesImportedAudioAndDoesNotReportCompletion() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let updates = ImportUpdateCollector()
        do {
            _ = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
                companyID: "", projectID: "", onUpdate: { updates.append($0) }, transcribe: { _, result, _ in
                    result(.init(startMS: 0, endMS: 300, text: "일부", isFinal: false))
                    throw FixtureError.failure
                })
            XCTFail("Expected transcription failure")
        } catch FixtureError.failure { }
        let session = try XCTUnwrap(fixture.store.listSessions().first)
        let snapshot = try fixture.store.snapshot(session.id)
        XCTAssertEqual(session.captureState, .ended)
        XCTAssertEqual(session.transcriptionState, "failed")
        XCTAssertEqual(snapshot.recordedDurationMS, 1_000)
        XCTAssertEqual(snapshot.segments.map(\.text), ["일부"])
        XCTAssertFalse(updates.values.contains { $0.stage == .completed })
        XCTAssertEqual(try Data(contentsOf: fixture.source), fixture.bytes)
    }

    func testCancellationDuringTranscriptionRetainsPlayableAudio() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let started = expectation(description: "Transcription started")
        let task = Task {
            try await AudioFileImport.run(url: fixture.source, store: fixture.store,
                companyID: "", projectID: "", onUpdate: { _ in }, transcribe: { _, _, _ in
                    started.fulfill()
                    try await Task.sleep(for: .seconds(30))
                })
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        let session = try XCTUnwrap(fixture.store.listSessions().first)
        XCTAssertEqual(session.captureState, .ended)
        XCTAssertEqual(session.transcriptionState, "failed")
        XCTAssertEqual(try fixture.store.snapshot(session.id).recordedDurationMS, 1_000)
    }

    func testInvalidFileDoesNotCreateRecord() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("not audio".utf8).write(to: fixture.source)
        do {
            _ = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
                companyID: "", projectID: "", onUpdate: { _ in }, transcribe: { _, _, _ in XCTFail("Must not transcribe") })
            XCTFail("Expected invalid file")
        } catch { }
        XCTAssertTrue(try fixture.store.listSessions().isEmpty)
    }

    func testExportFailureCannotReportComplete() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let updates = ImportUpdateCollector()
        do {
            _ = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
                companyID: "", projectID: "", onUpdate: { updates.append($0) }, transcribe: { _, result, _ in
                    result(.init(startMS: 0, endMS: 500, text: "저장 실패 시험", isFinal: true))
                    let read = fixture.store.root.appendingPathComponent("read")
                    try FileManager.default.removeItem(at: read)
                    try Data("block export".utf8).write(to: read)
                })
            XCTFail("Expected export failure")
        } catch { }
        XCTAssertFalse(updates.values.contains { $0.stage == .completed })
        XCTAssertEqual(try fixture.store.listSessions().first?.transcriptionState, "failed")
    }

    func testUnfinalizedResultsDoNotReportComplete() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            _ = try await AudioFileImport.run(url: fixture.source, store: fixture.store,
                companyID: "", projectID: "", onUpdate: { _ in }, transcribe: { _, result, _ in
                    result(.init(startMS: 0, endMS: 500, text: "미확정", isFinal: false))
                })
            XCTFail("Expected incomplete result")
        } catch { }
        XCTAssertEqual(try fixture.store.listSessions().first?.transcriptionState, "failed")
    }

    /// Explicit, reviewed synthetic content only; never downloads a model or opens a microphone.
    func testReviewedSyntheticAIFFThroughNativeImportAndExport() async throws {
        let source = try reviewedSyntheticFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-import-aiff-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try await assertNativeImport(source: source, root: root)
    }

    func testReviewedSyntheticM4AThroughNativeImportAndExport() async throws {
        let original = try reviewedSyntheticFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-import-m4a-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let compressed = root.appendingPathComponent("합성 압축 음성.m4a")
        let converter = Process()
        converter.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        converter.arguments = ["-f", "m4af", "-d", "aac", "-b", "64000", original.path, compressed.path]
        converter.standardOutput = FileHandle.nullDevice
        converter.standardError = FileHandle.nullDevice
        try converter.run()
        converter.waitUntilExit()
        XCTAssertEqual(converter.terminationStatus, 0, "Synthetic AAC conversion must succeed")
        guard converter.terminationStatus == 0 else { throw FixtureError.failure }
        try await assertNativeImport(source: compressed, root: root.appendingPathComponent("store"))
    }

    private func reviewedSyntheticFixture() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_SYNTHETIC_FIXTURE"] else {
            throw XCTSkip("Set RECORDER_SYNTHETIC_FIXTURE to the reviewed synthetic voice fixture")
        }
        let source = URL(fileURLWithPath: path)
        guard WaveFile.sha256(try Data(contentsOf: source)) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Fixture hash differs from the reviewed synthetic voice fixture")
        }
        return source
    }

    private func assertNativeImport(source: URL, root: URL) async throws {
        let store = try RecorderStore(root: root)
        let updates = ImportUpdateCollector()
        let id = try await AudioFileImport.run(url: source, store: store,
            companyID: "synthetic-test", projectID: "synthetic-test", onUpdate: { updates.append($0) })
        let snapshot = try store.snapshot(id)
        XCTAssertEqual(snapshot.session.captureState, .ended)
        XCTAssertEqual(snapshot.session.transcriptionState, "processed")
        XCTAssertGreaterThan(snapshot.recordedDurationMS, 30_000)
        XCTAssertFalse(snapshot.audio.isEmpty)
        XCTAssertFalse(snapshot.segments.isEmpty)
        XCTAssertTrue(snapshot.segments.allSatisfy { $0.state == .final && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        XCTAssertEqual(updates.values.last?.stage, .completed)
        XCTAssertEqual(updates.values.last?.fraction, 1)
        XCTAssertTrue(updates.values.filter { $0.stage == .transcribing }.allSatisfy { $0.fraction < 1 })
        let retained = root.appendingPathComponent("sessions/\(id.uuidString)/imported/source.\(source.pathExtension.lowercased())")
        XCTAssertEqual(try Data(contentsOf: retained), try Data(contentsOf: source))
        let base = root.appendingPathComponent("read/\(id.uuidString)")
        let pointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: base.appendingPathComponent("current.json")))
        let directory = base.appendingPathComponent(pointer.directory)
        let exported = try JSONCodec.decode(Snapshot.self, from: Data(contentsOf: directory.appendingPathComponent("transcript.json")))
        XCTAssertEqual(exported.segments, snapshot.segments)
        XCTAssertEqual(exported.session.transcriptionState, "processed")
        let markdown = try Data(contentsOf: directory.appendingPathComponent("transcript.md"))
        XCTAssertEqual(WaveFile.sha256(markdown), pointer.sha256["transcript.md"])
        XCTAssertFalse(String(decoding: markdown, as: UTF8.self).contains("전사 없음."))
    }

    private func makeFixture(channels: Int = 1, seconds: Int = 1) throws -> ImportFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("합성 오디오.wav")
        let count = 16_000 * channels * seconds
        let samples: [Int16] = (0..<count).map { index in
            let sign = index.isMultiple(of: 2) ? 1 : -1
            return Int16(sign * (index % 10_000))
        }
        let bytes = try WaveFile.encode(samples: samples, sampleRate: 16_000, channels: channels)
        try bytes.write(to: source)
        return ImportFixture(root: root, source: source, bytes: bytes,
                             store: try RecorderStore(root: root.appendingPathComponent("store")))
    }
}

private struct ImportFixture: Sendable {
    let root: URL
    let source: URL
    let bytes: Data
    let store: RecorderStore
}
private enum FixtureError: Error { case failure }
private final class ImportUpdateCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioImportUpdate] = []
    func append(_ value: AudioImportUpdate) { lock.withLock { storage.append(value) } }
    var values: [AudioImportUpdate] { lock.withLock { storage } }
}
