import Foundation
import RecorderCore
import XCTest
@testable import RecorderCapture

final class AudioFileTranscriberTests: XCTestCase, @unchecked Sendable {
    func testProgressIsMonotonicAndNeverSignalsSavedCompletion() {
        let collected = FileResults()
        let callbacks = FileTranscriptionCallbacks(onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        callbacks.advance(seconds: 0, duration: 100)
        callbacks.advance(seconds: 20, duration: 100)
        callbacks.advance(seconds: 10, duration: 100)
        callbacks.advance(seconds: .nan, duration: 100)
        callbacks.advance(seconds: .infinity, duration: 100)
        callbacks.advance(seconds: 40, duration: 0)
        callbacks.advance(seconds: 40, duration: .nan)
        callbacks.advance(seconds: 90, duration: 100)
        callbacks.advance(seconds: 100, duration: 100)
        callbacks.advance(seconds: 101, duration: 100)
        XCTAssertEqual(collected.progress, [0.2, 0.9, 0.99])
    }

    func testClosedCallbacksDropLateSDKResultsAndProgress() {
        let collected = FileResults()
        let callbacks = FileTranscriptionCallbacks(onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        callbacks.receive(LocalSpeechUpdate(startMS: 0, endMS: 100, text: "합성", isFinal: false))
        callbacks.close()
        callbacks.receive(LocalSpeechUpdate(startMS: 0, endMS: 100, text: "늦은 결과", isFinal: true))
        callbacks.advance(seconds: 90, duration: 100)
        XCTAssertEqual(collected.results.map(\.text), ["합성"])
        XCTAssertTrue(collected.progress.isEmpty)
    }

    func testAlreadyCancelledCallDoesNotReadFileOrEmitCallbacks() async throws {
        let collected = FileResults()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await AudioFileTranscriber.transcribe(url: URL(fileURLWithPath: "/nonexistent/synthetic.wav"),
                onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        }
        do { try await task.value; XCTFail("Cancelled operation must throw") }
        catch is CancellationError {}
        XCTAssertTrue(collected.results.isEmpty)
        XCTAssertTrue(collected.progress.isEmpty)
    }

    func testInvalidAudioReturnsSanitizedFailureWithoutCallbacks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-file-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("private-name.wav")
        try Data("not audio".utf8).write(to: url)
        let collected = FileResults()
        do {
            try await AudioFileTranscriber.transcribe(url: url,
                onResult: { collected.append($0) }, onProgress: { collected.append($0) })
            XCTFail("Malformed audio must fail")
        } catch {
            XCTAssertTrue(error is AudioFileTranscriptionError)
            XCTAssertFalse(error.localizedDescription.contains(url.lastPathComponent))
        }
        XCTAssertTrue(collected.results.isEmpty)
        XCTAssertTrue(collected.progress.isEmpty)
    }

    func testAppleSelectionCancelsBeforeReadingFileOrStartingFramework() async throws {
        let collected = FileResults()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await AudioFileTranscriber.transcribe(url: URL(fileURLWithPath: "/nonexistent/apple-fixture.wav"),
                engine: .appleSpeech, helper: URL(fileURLWithPath: "/must-not-launch-whisper"),
                onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        }
        do { try await task.value; XCTFail("Cancelled Apple selection must throw") }
        catch is CancellationError {}
        XCTAssertTrue(collected.results.isEmpty)
        XCTAssertTrue(collected.progress.isEmpty)
    }

    func testAppleRejectsMalformedAudioWithoutWhisperOrModelPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apple-invalid-file-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("private-name.wav")
        try Data("not audio".utf8).write(to: url)
        let collected = FileResults()
        do {
            try await AudioFileTranscriber.transcribe(url: url, engine: .appleSpeech,
                helper: URL(fileURLWithPath: "/must-not-launch-whisper"),
                onResult: { collected.append($0) }, onProgress: { collected.append($0) })
            XCTFail("Malformed audio must fail before Speech asset operations")
        } catch {
            XCTAssertTrue(error is AudioFileTranscriptionError)
            XCTAssertFalse(error.localizedDescription.contains(url.lastPathComponent))
        }
        XCTAssertTrue(collected.results.isEmpty)
        XCTAssertTrue(collected.progress.isEmpty)
    }

    func testSyntheticFileUsingInstalledKoreanModel() async throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_SYNTHETIC_FIXTURE"] else {
            throw XCTSkip("Set RECORDER_SYNTHETIC_FIXTURE to the reviewed synthetic voice fixture")
        }
        let url = URL(fileURLWithPath: path)
        guard WaveFile.sha256(try Data(contentsOf: url)) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Fixture hash differs from the reviewed synthetic voice fixture")
        }
        let collected = FileResults()
        try await AudioFileTranscriber.transcribe(url: url,
            onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        XCTAssertFalse(collected.results.filter(\.isFinal).isEmpty)
        XCTAssertTrue(collected.results.allSatisfy { $0.startMS >= 0 && $0.endMS >= $0.startMS })
        XCTAssertEqual(collected.progress.last, 0.99)
        XCTAssertEqual(collected.progress, collected.progress.sorted())
        XCTAssertTrue(collected.progress.allSatisfy { $0 < 1 })
    }

    func testReviewedSyntheticFileUsingAppleSpeechAnalyzer() async throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_APPLE_FILE_FIXTURE"] else {
            throw XCTSkip("Opt-in Apple file analysis uses the reviewed synthetic voice fixture only")
        }
        let url = URL(fileURLWithPath: path)
        guard WaveFile.sha256(try Data(contentsOf: url)) == "1bf98f1c929231c57afdd7a201d255b93dfa38e08a2bfcc97a5ccb5dde2fc507" else {
            throw XCTSkip("Fixture hash differs from the reviewed synthetic voice fixture")
        }
        let collected = FileResults()
        try await AudioFileTranscriber.transcribe(url: url, engine: .appleSpeech,
            helper: URL(fileURLWithPath: "/must-not-launch-whisper"),
            onResult: { collected.append($0) }, onProgress: { collected.append($0) })
        XCTAssertFalse(collected.results.filter(\.isFinal).isEmpty)
        XCTAssertTrue(collected.results.allSatisfy { $0.startMS >= 0 && $0.endMS >= $0.startMS })
        XCTAssertEqual(collected.progress.last, 0.99)
        XCTAssertEqual(collected.progress, collected.progress.sorted())
        XCTAssertTrue(collected.progress.allSatisfy { $0 < 1 })
    }
}

private final class FileResults: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [LocalSpeechUpdate] = []
    private var fractions: [Double] = []
    var results: [LocalSpeechUpdate] { lock.withLock { updates } }
    var progress: [Double] { lock.withLock { fractions } }
    func append(_ update: LocalSpeechUpdate) { lock.withLock { updates.append(update) } }
    func append(_ fraction: Double) { lock.withLock { fractions.append(fraction) } }
}
