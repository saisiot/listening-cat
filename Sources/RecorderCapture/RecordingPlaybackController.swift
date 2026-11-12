import AVFoundation
import Combine
import Foundation
import RecorderCore

/// Plays only saved local chunks. It never starts capture, requests permissions, or plays on load.
@MainActor public final class RecordingPlaybackController: ObservableObject {
    @Published public private(set) var isPlaying = false
    @Published public private(set) var positionMS: Int64 = 0
    @Published public private(set) var durationMS: Int64 = 0
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var isLoaded = false
    @Published public private(set) var canPlay = false
    @Published public private(set) var skipNotice: String?

    private let player: AVQueuePlayer
    private var timeline: PlaybackTimeline?
    private var root: URL?
    private var sessionID: UUID?
    private var generation = UUID()
    private var queued: [ObjectIdentifier: Int] = [:]
    private var unavailable: Set<Int> = []
    private var nextIndex = 0
    private var seeking = false
    private var timeObserver: Any?
    private var observers: [NSObjectProtocol] = []
    private var statusObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private let windowSize = 3

    public init() { player = AVQueuePlayer() }
    /// Internal injection lets integration tests exercise the queue with output explicitly muted.
    init(player: AVQueuePlayer) { self.player = player }
    isolated deinit { tearDown() }

    public func load(snapshot: Snapshot, root: URL) {
        clear()
        let value = PlaybackTimeline(snapshot: snapshot)
        timeline = value
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        sessionID = snapshot.session.id
        durationMS = value.durationMS
        isLoaded = true
        canPlay = !value.clips.isEmpty
        if value.excludedChunkCount > 0 { errorMessage = "손상되었거나 유효하지 않은 음원 조각 \(value.excludedChunkCount)개는 재생에서 제외했습니다." }
        if !canPlay { errorMessage = "재생할 수 있는 저장 음원이 없습니다." }
    }

    public func clear() {
        tearDown()
        timeline = nil; root = nil; sessionID = nil
        positionMS = 0; durationMS = 0; isLoaded = false; canPlay = false
        errorMessage = nil; skipNotice = nil; unavailable = []
    }

    public func play() {
        guard canPlay, let timeline else { return }
        if positionMS >= durationMS { rebuild(atMS: 0) }
        else if player.currentItem == nil { rebuild(atMS: positionMS) }
        guard player.currentItem != nil else { return }
        if let location = timeline.location(atMS: positionMS) { announceSkip(location) }
        isPlaying = true
        if !seeking { player.play() }
    }

    public func pause() {
        updatePosition()
        isPlaying = false
        player.pause()
    }

    public func seek(toMS milliseconds: Int64) {
        let resume = isPlaying
        rebuild(atMS: min(max(0, milliseconds), durationMS))
        if resume, player.currentItem != nil { isPlaying = true; if !seeking { player.play() } }
    }

    public func seekAndPlay(toMS milliseconds: Int64) {
        seek(toMS: milliseconds)
        // A transcript may extend beyond durable audio. Never turn such a click into a restart.
        guard player.currentItem != nil else { return }
        play()
    }

    private func tearDown() {
        generation = UUID()
        player.pause()
        isPlaying = false
        seeking = false
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []; statusObservers = [:]; queued = [:]
        player.removeAllItems()
    }

    private func rebuild(atMS milliseconds: Int64) {
        tearDown()
        positionMS = milliseconds
        skipNotice = nil
        guard let timeline else { return }
        guard let location = timeline.location(atMS: milliseconds) else {
            skipNotice = "선택한 시점 이후에 재생할 음원이 없습니다."
            return
        }
        announceSkip(location)
        positionMS = location.sessionMS
        nextIndex = location.clipIndex
        let token = generation
        installObservers(token: token)
        fillWindow()
        guard let item = player.currentItem, let index = queued[ObjectIdentifier(item)] else { return }
        let offset = index == location.clipIndex ? location.offsetMS : 0
        positionMS = timeline.clips[index].startMS + offset
        if index != location.clipIndex, positionMS > milliseconds {
            announceSkip(from: milliseconds, to: positionMS, kind: .missing)
        }
        seeking = true
        player.seek(to: CMTime(value: offset, timescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.seeking = false
                guard finished else {
                    self.isPlaying = false
                    self.player.pause()
                    self.errorMessage = "선택한 음원 위치로 이동하지 못했습니다."
                    return
                }
                self.updatePosition()
                if self.isPlaying { self.player.play() }
            }
        }
    }

    private func installObservers(token: UUID) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 100, timescale: 1_000), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.fillWindow()
                self.updatePosition()
            }
        }
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            let failed = name == AVPlayerItem.failedToPlayToEndTimeNotification
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let item = notification.object as? AVPlayerItem else { return }
                let identity = ObjectIdentifier(item)
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token, let index = self.queued[identity] else { return }
                    if failed { self.fail("저장 음원을 재생할 수 없습니다.", at: index) }
                    else { self.didFinish(identity: identity, index: index) }
                }
            })
        }
    }

    private func fillWindow() {
        guard let timeline else { return }
        while player.items().count < windowSize, nextIndex < timeline.clips.count {
            let index = nextIndex
            nextIndex += 1
            if unavailable.contains(index) { continue }
            do {
                let url = try validatedURL(for: timeline.clips[index].chunk)
                let item = AVPlayerItem(url: url)
                let identity = ObjectIdentifier(item)
                queued[identity] = index
                let token = generation
                statusObservers[identity] = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
                    guard observed.status == .failed else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.queued[identity] != nil else { return }
                        self.fail("저장 음원을 재생할 수 없습니다.", at: index)
                    }
                }
                player.insert(item, after: nil)
            } catch {
                unavailable.insert(index)
                errorMessage = "저장 음원 조각을 읽을 수 없어 제외했습니다: \(error)"
            }
        }
        canPlay = timeline.clips.indices.contains { !unavailable.contains($0) }
    }

    private func didFinish(identity: ObjectIdentifier, index: Int) {
        guard let timeline else { return }
        queued[identity] = nil; statusObservers[identity] = nil
        // Notifications can arrive before the queue has removed its completed current item.
        // Remove only that exact item, so refill and terminal detection do not depend on ordering.
        if let completed = player.items().first(where: { ObjectIdentifier($0) == identity }) { player.remove(completed) }
        fillWindow()
        let next = queued.values.filter { $0 > index }.min()
        if let next {
            let previousEnd = timeline.clips[index].endMS
            let start = timeline.clips[next].startMS
            if start > previousEnd { announceSkip(from: previousEnd, to: start, kind: timeline.gapKind(in: previousEnd..<start)) }
        } else {
            if timeline.clips[index].endMS < durationMS {
                let end = timeline.clips[index].endMS
                announceSkip(from: end, to: durationMS, kind: timeline.gapKind(in: end..<durationMS))
            }
            positionMS = durationMS
            isPlaying = false
            player.pause()
        }
    }

    private func updatePosition() {
        guard !seeking, let timeline, let item = player.currentItem, let index = queued[ObjectIdentifier(item)] else { return }
        let seconds = item.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        let clip = timeline.clips[index]
        positionMS = clip.startMS + Int64(min(seconds * 1_000, Double(clip.endMS - clip.startMS)))
    }

    private func fail(_ message: String, at index: Int) {
        unavailable.insert(index)
        pause()
        tearDown()
        errorMessage = message
        canPlay = timeline?.clips.indices.contains { !unavailable.contains($0) } ?? false
    }

    private func announceSkip(_ location: PlaybackTimeline.Location) {
        guard let range = location.skippedRange, let kind = location.skippedKind else { return }
        announceSkip(from: range.lowerBound, to: range.upperBound, kind: kind)
    }

    private func announceSkip(from: Int64, to: Int64, kind: PlaybackTimeline.GapKind) {
        let label = kind == .pause ? "녹음 일시정지 구간" : "음원이 없는 구간"
        skipNotice = "\(label)을 건너뛰었습니다 (\(max(0, to - from) / 1_000)초)."
    }

    private func validatedURL(for chunk: AudioChunk) throws -> URL {
        guard let root, let sessionID, root.isFileURL else { throw RecorderError.invalid("Local playback root") }
        let parts = chunk.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "sessions", parts[1] == Substring(sessionID.uuidString),
              parts[2] == "audio", parts[3] == Substring("\(chunk.id.uuidString).wav") else {
            throw RecorderError.invalid("Audio path outside this recording")
        }
        let directory = root.appendingPathComponent("sessions/\(sessionID.uuidString)/audio").standardizedFileURL
        let url = root.appendingPathComponent(chunk.relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.deletingLastPathComponent() == directory,
              directory.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/") else {
            throw RecorderError.invalid("Audio symlink leaves the recording directory")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == chunk.byteCount,
              chunk.byteCount >= 44, chunk.byteCount <= 16 * 1_024 * 1_024 else {
            throw RecorderError.invalid("Audio file size or type")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard WaveFile.sha256(data) == chunk.sha256 else { throw RecorderError.invalid("Audio hash mismatch") }
        let pcm = try WaveFile.decode(data)
        guard pcm.sampleRate == chunk.sampleRate, pcm.channels == chunk.channels,
              Int64(pcm.samples.count / pcm.channels) == chunk.sampleCount else {
            throw RecorderError.invalid("Audio format differs from the saved recording")
        }
        return url
    }
}
