import Foundation
import XCTest
@testable import RecorderCore

final class LibraryExportTests: XCTestCase {
    func testLibraryDurationsExcludePausesAndIncludeMergedEmptyAndTrashedRecords() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let first = try store.createSession(title: "일시정지 포함")
        _ = try appendSecond(store, id: first.id, atMS: 0)
        try store.transition(first.id, to: .paused, atMS: 1_000)
        try store.transition(first.id, to: .recording, atMS: 10_000)
        _ = try appendSecond(store, id: first.id, atMS: 10_000)
        try store.transition(first.id, to: .ended, atMS: 11_000)
        let second = try store.createSession(title: "짧은 녹음")
        _ = try appendSecond(store, id: second.id, atMS: 0)
        try store.transition(second.id, to: .ended, atMS: 1_000)
        let merged = try store.mergeSessions([first.id, second.id], title: "합친 녹음")
        let empty = try store.createSession(title: "음원 없음")
        try store.transition(empty.id, to: .ended, atMS: 0)
        try store.trashSessions([second.id])
        XCTAssertEqual(try store.recordedDurations(), [first.id: 2_000, second.id: 1_000, merged.id: 3_000, empty.id: 0])
        XCTAssertEqual(try store.snapshot(first.id).lastDurableEndMS, 11_000)
        // Duration lookup does not parse unrelated transcript or event payloads.
        let database = try Database(url: root.appendingPathComponent("recorder.sqlite"))
        try database.execute("UPDATE events SET payload='unreadable event fixture'")
        XCTAssertEqual(try store.recordedDurations()[merged.id], 3_000)
    }

    func testLibraryDurationsExcludeAudioMarkedDamagedByRecovery() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "손상 음원 시험")
        let chunk = try appendSecond(store, id: session.id, atMS: 0)
        try store.transition(session.id, to: .ended, atMS: 1_000)
        try FileManager.default.removeItem(at: root.appendingPathComponent(chunk.relativePath))
        _ = try store.recover()
        XCTAssertEqual(try store.recordedDurations()[session.id], 0)
    }

    func testStandaloneMarkdownMatchesSnapshotExportAndReplacesExistingFile() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RecorderStore(root: directory.appendingPathComponent("store"))
        let session = try makeTranscriptRecord(store)
        try store.transition(session.id, to: .ended, atMS: 1_000)
        let pointerURL = try store.exportSnapshot(session.id)
        let pointer = try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: pointerURL))
        let expected = try Data(contentsOf: pointerURL.deletingLastPathComponent().appendingPathComponent(pointer.directory).appendingPathComponent("transcript.md"))
        let output = directory.appendingPathComponent("내 전사록.md")
        try Data("older export".utf8).write(to: output)
        try store.exportMarkdown(session.id, to: output)
        XCTAssertEqual(try Data(contentsOf: output), expected)
        let text = String(decoding: expected, as: UTF8.self)
        XCTAssertTrue(text.contains("합성 전사 문장"))
        XCTAssertTrue(text.contains("## 전사"))
    }

    func testStandaloneMarkdownSupportsLiveAndInterruptedSnapshots() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RecorderStore(root: directory.appendingPathComponent("store"))
        let session = try makeTranscriptRecord(store)
        let output = directory.appendingPathComponent("진행 기록.md")
        try store.exportMarkdown(session.id, to: output)
        var text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertTrue(text.contains("녹음 상태: recording"))
        XCTAssertTrue(text.contains("합성 전사 문장"))
        try store.transition(session.id, to: .interrupted, atMS: 1_000)
        try store.exportMarkdown(session.id, to: output)
        text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertTrue(text.contains("녹음 상태: interrupted"))
    }

    func testStandaloneMarkdownRejectsInternalPathsAndSymlinkAliases() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("store")
        let store = try RecorderStore(root: root)
        let session = try makeTranscriptRecord(store)
        let chunk = try XCTUnwrap(store.snapshot(session.id).audio.first)
        let originalURL = root.appendingPathComponent(chunk.relativePath)
        let original = try Data(contentsOf: originalURL)
        XCTAssertThrowsError(try store.exportMarkdown(session.id, to: originalURL))
        XCTAssertThrowsError(try store.exportMarkdown(session.id, to: root.appendingPathComponent("export.md")))
        let alias = directory.appendingPathComponent("store-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try store.exportMarkdown(session.id, to: alias.appendingPathComponent("export.md")))
        let fileAlias = directory.appendingPathComponent("audio-alias.md")
        try FileManager.default.createSymbolicLink(at: fileAlias, withDestinationURL: originalURL)
        XCTAssertThrowsError(try store.exportMarkdown(session.id, to: fileAlias))
        XCTAssertEqual(try Data(contentsOf: originalURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("export.md").path))
    }

    func testStandaloneMarkdownFailurePreservesDestinationAndStore() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RecorderStore(root: directory.appendingPathComponent("store"))
        let session = try makeTranscriptRecord(store)
        let output = directory.appendingPathComponent("existing.md")
        let old = Data("existing document".utf8)
        try old.write(to: output)
        XCTAssertThrowsError(try store.exportMarkdown(UUID(), to: output))
        XCTAssertEqual(try Data(contentsOf: output), old)
        let impossible = directory.appendingPathComponent("missing-parent/export.md")
        XCTAssertThrowsError(try store.exportMarkdown(session.id, to: impossible))
        XCTAssertFalse(FileManager.default.fileExists(atPath: impossible.path))
        XCTAssertEqual(try store.snapshot(session.id).segments.map(\.text), ["합성 전사 문장"])
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("library-export-tests-\(UUID())")
    }

    private func appendSecond(_ store: RecorderStore, id: UUID, atMS: Int64) throws -> AudioChunk {
        try store.appendAudio(sessionID: id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: atMS,
                              samples: [Int16](repeating: 0, count: 16_000))
    }

    private func makeTranscriptRecord(_ store: RecorderStore) throws -> Session {
        let session = try store.createSession(title: "내보내기 시험")
        _ = try appendSecond(store, id: session.id, atMS: 0)
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(),
            revision: 1, orderKey: 0, startMS: 0, endMS: 1_000, text: "합성 전사 문장", state: .final))
        return session
    }
}
