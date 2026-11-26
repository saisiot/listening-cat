import Foundation
import XCTest
@testable import RecorderCore

final class SnapshotRetentionTests: XCTestCase {
    func testExportsRetainTheExactPreviousGenerationEvenWithTheSameCursor() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "스냅샷 보존 시험")
        let pointerURL = try store.exportSnapshot(session.id)
        let first = try pointer(at: pointerURL)
        try store.exportSnapshot(session.id)
        let previous = try pointer(at: pointerURL)
        try store.exportSnapshot(session.id)
        let current = try pointer(at: pointerURL)
        XCTAssertEqual(first.cursor, current.cursor)
        XCTAssertEqual(previous.cursor, current.cursor)
        XCTAssertEqual(current.retainedDirectories, [previous.directory])
        XCTAssertEqual(try snapshotNames(at: pointerURL), Set([name(previous), name(current)]))
        try verifyFiles(previous, at: pointerURL)
        try verifyFiles(current, at: pointerURL)
    }

    func testStartupPrunesLegacyAndIncompleteGenerationsOnlyInsideOwnedDirectories() throws {
        let root = temporaryRoot()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "이전 스냅샷 정리 시험")
        let pointerURL = try store.exportSnapshot(session.id)
        let current = try pointer(at: pointerURL)
        let snapshots = pointerURL.deletingLastPathComponent().appendingPathComponent("snapshots")
        let currentDirectory = directory(current, at: pointerURL)
        let old = snapshots.appendingPathComponent("\(current.cursor.sequence)-\(UUID().uuidString)")
        let previous = snapshots.appendingPathComponent("\(current.cursor.sequence)-\(UUID().uuidString)")
        let interrupted = snapshots.appendingPathComponent("\(current.cursor.sequence)-\(UUID().uuidString)")
        let foreign = snapshots.appendingPathComponent("\(current.cursor.sequence)-\(UUID().uuidString)")
        let other = snapshots.appendingPathComponent("keep-me")
        let symlink = snapshots.appendingPathComponent("\(current.cursor.sequence)-\(UUID().uuidString)")
        try manager.copyItem(at: currentDirectory, to: old)
        try manager.copyItem(at: currentDirectory, to: previous)
        for folder in [interrupted, foreign, other] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try manager.createSymbolicLink(at: symlink, withDestinationURL: other)
        let foreignFile = foreign.appendingPathComponent("unrecognized.txt")
        let payload = Data("keep".utf8)
        try payload.write(to: foreignFile)
        for (index, folder) in [old, previous, currentDirectory, interrupted].enumerated() {
            try manager.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))],
                                      ofItemAtPath: folder.path)
        }
        let encoded = try Data(contentsOf: pointerURL)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "retainedDirectories")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        try legacyData.write(to: pointerURL)

        store.pruneReadSnapshots()

        XCTAssertEqual(try Data(contentsOf: pointerURL), legacyData)
        XCTAssertEqual(try snapshotNames(at: pointerURL), Set([currentDirectory, previous, foreign, other, symlink].map(\.lastPathComponent)))
        XCTAssertEqual(try Data(contentsOf: foreignFile), payload)
        try verifyFiles(current, at: pointerURL)
    }

    func testCurrentOnlyPublicationReportsAnIncompletePruneAndCanRetry() throws {
        let root = temporaryRoot()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "교체 스냅샷 정리 시험")
        let pointerURL = try store.exportSnapshot(session.id)
        let previous = try pointer(at: pointerURL)
        let unexpectedFile = directory(previous, at: pointerURL).appendingPathComponent("unrecognized.txt")
        try Data("keep".utf8).write(to: unexpectedFile)

        XCTAssertThrowsError(try store.exportSnapshot(session.id, keepPrevious: false))
        let alreadyPublished = try pointer(at: pointerURL)
        XCTAssertNotEqual(alreadyPublished.directory, previous.directory)
        XCTAssertEqual(alreadyPublished.retainedDirectories, [])
        XCTAssertTrue(manager.fileExists(atPath: unexpectedFile.path))
        try verifyFiles(alreadyPublished, at: pointerURL)

        try manager.removeItem(at: unexpectedFile)
        try store.exportSnapshot(session.id, keepPrevious: false)
        let current = try pointer(at: pointerURL)
        store.pruneReadSnapshots()
        XCTAssertEqual(try snapshotNames(at: pointerURL), [name(current)])
        try verifyFiles(current, at: pointerURL)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-retention-\(UUID())", isDirectory: true)
    }

    private func pointer(at url: URL) throws -> SnapshotPointer {
        try JSONCodec.decode(SnapshotPointer.self, from: Data(contentsOf: url))
    }

    private func name(_ generation: SnapshotPointer) -> String { URL(fileURLWithPath: generation.directory).lastPathComponent }

    private func directory(_ generation: SnapshotPointer, at pointer: URL) -> URL {
        pointer.deletingLastPathComponent().appendingPathComponent(generation.directory)
    }

    private func snapshotNames(at pointer: URL) throws -> Set<String> {
        let snapshots = pointer.deletingLastPathComponent().appendingPathComponent("snapshots")
        return Set(try FileManager.default.contentsOfDirectory(atPath: snapshots.path))
    }

    private func verifyFiles(_ generation: SnapshotPointer, at pointer: URL) throws {
        let folder = directory(generation, at: pointer)
        for (file, hash) in generation.sha256 {
            XCTAssertEqual(try WaveFile.sha256(Data(contentsOf: folder.appendingPathComponent(file))), hash)
        }
    }
}
