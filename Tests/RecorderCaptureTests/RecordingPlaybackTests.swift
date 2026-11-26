import AVFoundation
import Foundation
import XCTest
@testable import RecorderCapture
@testable import RecorderCore

final class RecordingPlaybackTests: XCTestCase {
    @MainActor func testLoadSeekAndClearNeverAutoplaySyntheticRecording() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic playback")
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
            samples: [Int16](repeating: 0, count: 96_000), sampleRate: 48_000)
        try store.transition(session.id, to: .paused, atMS: 2_000)
        try store.transition(session.id, to: .recording, atMS: 5_000)
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 5_000,
            samples: [Int16](repeating: 0, count: 22_050), sampleRate: 44_100)
        try store.transition(session.id, to: .ended, atMS: 5_500)
        let controller = RecordingPlaybackController()
        controller.load(snapshot: try store.snapshot(session.id), root: root)
        XCTAssertTrue(controller.isLoaded)
        XCTAssertTrue(controller.canPlay)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.positionMS, 0)
        XCTAssertEqual(controller.durationMS, 5_500)
        controller.seek(toMS: 3_000)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.positionMS, 5_000)
        XCTAssertTrue(controller.skipNotice?.contains("일시정지") == true)
        controller.seek(toMS: Int64.max)
        XCTAssertEqual(controller.positionMS, 5_500)
        controller.clear()
        XCTAssertFalse(controller.isLoaded)
        XCTAssertFalse(controller.canPlay)
        XCTAssertEqual(controller.durationMS, 0)
        XCTAssertEqual(controller.positionMS, 0)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor func testTamperedOrMissingAudioIsReportedWithoutOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic playback")
        let chunk = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
            samples: [Int16](repeating: 0, count: 32_000))
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let snapshot = try store.snapshot(session.id)
        let controller = RecordingPlaybackController()
        var bytes = try Data(contentsOf: root.appendingPathComponent(chunk.relativePath))
        bytes[44] = 1
        try bytes.write(to: root.appendingPathComponent(chunk.relativePath))
        controller.load(snapshot: snapshot, root: root)
        controller.seek(toMS: 0)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.canPlay)
        XCTAssertNotNil(controller.errorMessage)
        controller.clear()
        try FileManager.default.removeItem(at: root.appendingPathComponent(chunk.relativePath))
        controller.load(snapshot: snapshot, root: root)
        controller.seek(toMS: 0)
        XCTAssertFalse(controller.canPlay)
        XCTAssertNotNil(controller.errorMessage)
    }

    @MainActor func testSymlinkCannotPlayFileOutsideRecordingDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-test-\(UUID())")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-playback-test-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic confinement")
        let chunk = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
            samples: [Int16](repeating: 0, count: 32_000))
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let snapshot = try store.snapshot(session.id)
        let original = root.appendingPathComponent(chunk.relativePath)
        try FileManager.default.moveItem(at: original, to: outside)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: outside)
        let controller = RecordingPlaybackController()
        controller.load(snapshot: snapshot, root: root)
        controller.seek(toMS: 0)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.canPlay)
        XCTAssertTrue(controller.errorMessage?.contains("symlink") == true)
    }

    @MainActor func testTranscriptClickBeyondSavedAudioNeverRestartsBeginning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic transcript tail")
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0, sessionStartMS: 0,
            samples: [Int16](repeating: 0, count: 32_000))
        _ = try store.applyTranscript(TranscriptSegment(id: UUID(), sessionID: session.id, sourceRunID: UUID(),
            revision: 1, orderKey: 0, startMS: 8_000, endMS: 12_000, text: "Synthetic tail", state: .final))
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let controller = RecordingPlaybackController()
        controller.load(snapshot: try store.snapshot(session.id), root: root)
        XCTAssertEqual(controller.durationMS, 12_000)
        // Each request has no playable successor; none may reach AVPlayer.play().
        for request in [Int64(2_000), 8_000, 12_000, Int64.max] {
            controller.seekAndPlay(toMS: request)
            XCTAssertFalse(controller.isPlaying)
            XCTAssertEqual(controller.positionMS, min(request, 12_000))
            XCTAssertTrue(controller.skipNotice?.contains("재생할 음원이 없습니다") == true)
        }
    }

    @MainActor func testMutedMixedFormatQueuePlaysAcrossWindowAndPauseGapThenHonorsPauseAndClear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("muted-synthetic-playback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Muted synthetic queue only")
        let starts: [Int64] = [0, 160, 2_320, 2_480, 2_640]
        let rates = [16_000, 48_000, 16_000, 48_000, 16_000]
        for index in starts.indices {
            if index == 2 {
                try store.transition(session.id, to: .paused, atMS: 320)
                try store.transition(session.id, to: .recording, atMS: 2_320)
            }
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
                sessionStartMS: starts[index], samples: [Int16](repeating: 0, count: rates[index] * 160 / 1_000),
                sampleRate: rates[index], format: index.isMultiple(of: 2) ? .wav : .opus)
        }
        try store.transition(session.id, to: .ended, atMS: 2_800)

        let mutedPlayer = AVQueuePlayer()
        mutedPlayer.isMuted = true
        // Keep this guard before every path that can invoke play; this test must never emit sound.
        guard mutedPlayer.isMuted else { XCTFail("Synthetic playback requires a muted player"); return }
        let controller = RecordingPlaybackController(player: mutedPlayer)
        defer { controller.clear() }
        let snapshot = try store.snapshot(session.id)
        XCTAssertEqual(snapshot.audio.map(\.verifiedAudioFormat), [.wav, .opus, .wav, .opus, .wav])
        controller.load(snapshot: snapshot, root: root)
        controller.seek(toMS: 80)
        XCTAssertEqual(controller.positionMS, 80)
        XCTAssertEqual(mutedPlayer.items().count, 3)
        XCTAssertFalse(controller.isPlaying)
        controller.play()
        XCTAssertTrue(controller.isPlaying)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        var sawAdvancingPlayer = false
        var observedItems: Set<ObjectIdentifier> = []
        while controller.isPlaying, clock.now < deadline {
            XCTAssertTrue(mutedPlayer.isMuted)
            XCTAssertLessThanOrEqual(mutedPlayer.items().count, 3)
            if let item = mutedPlayer.currentItem {
                observedItems.insert(ObjectIdentifier(item))
                if mutedPlayer.rate > 0, item.currentTime().seconds > 0 { sawAdvancingPlayer = true }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(sawAdvancingPlayer, "The muted AVQueuePlayer must actually advance media time; status=\(mutedPlayer.status.rawValue), timeControl=\(mutedPlayer.timeControlStatus.rawValue), waiting=\(mutedPlayer.reasonForWaitingToPlay?.rawValue ?? "none"), item=\(mutedPlayer.currentItem?.status.rawValue ?? -1), error=\(String(describing: mutedPlayer.currentItem?.error))")
        XCTAssertGreaterThanOrEqual(observedItems.count, 3)
        XCTAssertFalse(controller.isPlaying, "Five short clips should finish within four seconds")
        XCTAssertEqual(controller.positionMS, 2_800)
        XCTAssertTrue(controller.skipNotice?.contains("일시정지") == true)
        XCTAssertNil(controller.errorMessage)

        guard mutedPlayer.isMuted else { XCTFail("Synthetic playback requires a muted player"); return }
        controller.seek(toMS: 2_500)
        controller.play()
        controller.pause()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(mutedPlayer.rate, 0)
        XCTAssertLessThanOrEqual(abs(controller.positionMS - 2_500), 2)

        guard mutedPlayer.isMuted else { XCTFail("Synthetic playback requires a muted player"); return }
        controller.seekAndPlay(toMS: 80)
        controller.clear()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(controller.isLoaded)
        XCTAssertEqual(controller.positionMS, 0)
        XCTAssertEqual(controller.durationMS, 0)
        XCTAssertEqual(mutedPlayer.rate, 0)
        XCTAssertTrue(mutedPlayer.items().isEmpty)
        XCTAssertNil(controller.errorMessage)
    }
    @MainActor func testMutedPlaybackAcrossNextDayResumeFinishesAtCumulativeElapsedTime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("next-day-playback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic next-day playback")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let dayMS: Int64 = 86_400_000
        for index in 0..<2 {
            let start: Int64 = index == 0 ? 0 : dayMS + 300
            if index == 1 { try store.reopenSession(session.id, atMS: start) }
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
                sessionStartMS: start, samples: [Int16](repeating: 0, count: 4_800),
                recordedAt: date.addingTimeInterval(Double(start) / 1_000))
            try store.transition(session.id, to: .ended, atMS: start + 300)
        }
        let snapshot = try store.snapshot(session.id)
        let elapsed = ElapsedTimeline(snapshot: snapshot, policy: .excludingKnownPauses)
        XCTAssertEqual(elapsed.durationMS, 600)
        let player = AVQueuePlayer()
        player.isMuted = true
        guard player.isMuted else { XCTFail("Synthetic playback requires muted output"); return }
        let controller = RecordingPlaybackController(player: player)
        defer { controller.clear() }
        controller.load(snapshot: snapshot, root: root)
        controller.play()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        var advanced = false
        var sawSecondDay = false
        while controller.isPlaying, clock.now < deadline {
            XCTAssertTrue(player.isMuted)
            if player.rate > 0, (player.currentItem?.currentTime().seconds ?? 0) > 0 { advanced = true }
            if controller.positionMS >= dayMS { sawSecondDay = true }
            XCTAssertLessThanOrEqual(elapsed.elapsedMS(atSessionMS: controller.positionMS), 600)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(advanced, "The player must actually render the muted synthetic media")
        XCTAssertTrue(sawSecondDay, "Playback must cross the original next-day boundary")
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.positionMS, dayMS + 600)
        XCTAssertEqual(elapsed.elapsedMS(atSessionMS: controller.positionMS), 600)
        XCTAssertEqual(try store.snapshot(session.id).audio, snapshot.audio)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor func testMissingFirstChunkSkipsToValidSuccessorAndClearRejectsPendingSeek() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-missing-head-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Missing synthetic head")
        let missing = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000))
        _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
            sessionStartMS: 1_000, samples: [Int16](repeating: 0, count: 16_000))
        try store.transition(session.id, to: .ended, atMS: 2_000)
        let snapshot = try store.snapshot(session.id)
        try FileManager.default.removeItem(at: root.appendingPathComponent(missing.relativePath))
        let player = AVQueuePlayer()
        player.isMuted = true
        let controller = RecordingPlaybackController(player: player)
        controller.load(snapshot: snapshot, root: root)
        controller.seek(toMS: 500)
        XCTAssertEqual(controller.positionMS, 1_000)
        XCTAssertTrue(controller.canPlay)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(player.items().count, 1)
        XCTAssertTrue(controller.skipNotice?.contains("음원이 없는 구간") == true)
        XCTAssertNotNil(controller.errorMessage)
        controller.seek(toMS: 1_500)
        controller.clear()
        // Both seek completion callbacks must be ignored after clear changes the generation.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(controller.isLoaded)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.positionMS, 0)
        XCTAssertNil(controller.errorMessage)
        XCTAssertTrue(player.items().isEmpty)
    }

    @MainActor func testLoadingAnotherRecordingInvalidatesPendingSeekAndPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        var snapshots: [Snapshot] = []
        for seconds in [2, 3] {
            let session = try store.createSession(title: "Synthetic \(seconds)")
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
                sessionStartMS: 0, samples: [Int16](repeating: 0, count: 16_000 * seconds))
            try store.transition(session.id, to: .ended, atMS: Int64(seconds * 1_000))
            snapshots.append(try store.snapshot(session.id))
        }
        let player = AVQueuePlayer()
        player.isMuted = true
        guard player.isMuted else { XCTFail("Playback must be muted"); return }
        let controller = RecordingPlaybackController(player: player)
        defer { controller.clear() }
        controller.load(snapshot: snapshots[0], root: root)
        controller.seekAndPlay(toMS: 1_000)
        controller.load(snapshot: snapshots[1], root: root)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(controller.isLoaded)
        XCTAssertTrue(controller.canPlay)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.durationMS, 3_000)
        XCTAssertEqual(controller.positionMS, 0)
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(player.items().isEmpty)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor func testSyntheticCompletionNotificationsRefillWindowAndFinishAcrossGap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("playback-notifications-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RecorderStore(root: root)
        let session = try store.createSession(title: "Synthetic completion notifications")
        let starts: [Int64] = [0, 1_000, 4_000, 5_000, 6_000]
        for index in starts.indices {
            if index == 2 {
                try store.transition(session.id, to: .paused, atMS: 2_000)
                try store.transition(session.id, to: .recording, atMS: 4_000)
            }
            _ = try store.appendAudio(sessionID: session.id, captureRunID: UUID(), sampleStart: 0,
                sessionStartMS: starts[index], samples: [Int16](repeating: 0, count: 16_000))
        }
        try store.transition(session.id, to: .ended, atMS: 7_000)
        let player = AVQueuePlayer()
        player.isMuted = true
        let controller = RecordingPlaybackController(player: player)
        defer { controller.clear() }
        controller.load(snapshot: try store.snapshot(session.id), root: root)
        controller.seek(toMS: 0)
        XCTAssertEqual(player.items().count, 3)
        var completedItems: [AVPlayerItem] = []
        for index in starts.indices {
            let item = try XCTUnwrap(player.currentItem)
            completedItems.append(item)
            // Do not invoke play: inject the same framework notification to exercise queue state only.
            NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            for _ in 0..<100 {
                if player.currentItem !== item { break }
                await Task.yield()
            }
            XCTAssertFalse(player.items().contains(where: { $0 === item }))
            XCTAssertEqual(player.items().count, min(3, starts.count - index - 1))
            XCTAssertFalse(controller.isPlaying)
            if index == 1 { XCTAssertTrue(controller.skipNotice?.contains("일시정지") == true) }
        }
        XCTAssertEqual(Set(completedItems.map(ObjectIdentifier.init)).count, 5)
        XCTAssertEqual(controller.positionMS, 7_000)
        XCTAssertTrue(player.items().isEmpty)
        XCTAssertNil(controller.errorMessage)
        // Duplicate and unrelated notifications must not mutate the completed state.
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: completedItems[0])
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: AVPlayerItem(url: root))
        await Task.yield()
        XCTAssertEqual(controller.positionMS, 7_000)
        XCTAssertTrue(player.items().isEmpty)
    }

}
