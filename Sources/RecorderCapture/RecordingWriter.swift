import Foundation
import RecorderCore

public struct CaptureMeterValue: Sendable {
    public let level: Float
    public let clipped: Bool
    public let capturedFrames: Int64
}
/// Display scale only. Never applied to captured or saved samples.
public enum InputLevelScale {
    public static let floorDB: Float = -60
    public static func decibels(_ amplitude: Float) -> Float {
        guard amplitude.isFinite, amplitude > 0 else { return -.infinity }
        return 20 * log10(amplitude)
    }
    public static func fraction(_ amplitude: Float) -> Float {
        min(1, max(0, (decibels(amplitude) - floorDB) / -floorDB))
    }
}
public final class CaptureMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = CaptureMeterValue(level: 0, clipped: false, capturedFrames: 0)
    private var pendingLevel: Float = 0
    private var pendingClipped = false
    private var lastArrival: TimeInterval = 0
    public init() {}
    public func accept(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
        lock.lock(); defer { lock.unlock() }
        lastArrival = ProcessInfo.processInfo.systemUptime
        value = CaptureMeterValue(level: rms, clipped: peak >= 0.99, capturedFrames: value.capturedFrames + Int64(samples.count))
        pendingLevel = max(pendingLevel, rms)
        pendingClipped = pendingClipped || value.clipped
    }
    public func read(maxAge: TimeInterval = .infinity) -> CaptureMeterValue {
        lock.lock(); defer { lock.unlock() }
        if ProcessInfo.processInfo.systemUptime - lastArrival >= maxAge {
            pendingLevel = 0; pendingClipped = false
            return CaptureMeterValue(level: 0, clipped: false, capturedFrames: value.capturedFrames)
        }
        // Preserve short syllables and clipping between UI refreshes; release on the next read.
        let result = CaptureMeterValue(level: max(value.level, pendingLevel), clipped: value.clipped || pendingClipped,
                                       capturedFrames: value.capturedFrames)
        pendingLevel = 0; pendingClipped = false
        return result
    }
}

/// Bounded callback ingress. Only this serial queue touches chunk assembly and the mapper.
public final class RecordingWriter: @unchecked Sendable {
    public let meter = CaptureMeter()
    public let sessionID: UUID
    private let store: RecorderStore
    private let runID = UUID()
    private let sourceRunID = UUID()
    private let transcriptionModel: WhisperModel?
    private let transcriptionEngine: TranscriptionEngine?
    private let deviceID: String
    private let originHostSeconds: Double
    private let clockReference: RecordingClockReference
    private let onCaptureRun: @Sendable () -> Void
    private let minimumOffsetMS: Int64
    private let queue: DispatchQueue
    private let gate = NSLock()
    private var accepting = true
    private var queuedAudio = 0
    private var queuedTranscripts = 0
    private var captureInterrupted = false
    private var transcriptIngressFailed = false
    private let capacity: Int
    private var storageFailed = false // only queue
    private var fileFormat: RecordingFileFormat // only queue
    private var transcriptFailed = false // only queue
    private var sampleRate: Int?
    private var firstHost: Double?
    private var runOffsetMS: Int64 = 0
    private var framePosition: Int64 = 0
    private var committedFrames: Int64 = 0
    private var pending: [Int16] = []
    private var mapper: StreamingTranscriptMapper?
    private let onCommit: @Sendable (AudioChunk) -> Void
    private let onOpusFallback: @Sendable () -> Void
    private let onStorageFailure: @Sendable (String) -> Void
    private let onTranscriptFailure: @Sendable (String) -> Void
    private let onTranscript: @Sendable ([TranscriptSegment]) -> Void

    public init(store: RecorderStore, sessionID: UUID, deviceID: String, originHostSeconds: Double, minimumOffsetMS: Int64 = 0, capacity: Int = 64, transcriptionModel: WhisperModel? = nil,
                transcriptionEngine: TranscriptionEngine? = nil, clockReference: RecordingClockReference = .now(),
                fileFormat: RecordingFileFormat = .wav,
                onCaptureRun: @escaping @Sendable () -> Void = {},
                onCommit: @escaping @Sendable(AudioChunk)->Void = { _ in },
                onOpusFallback: @escaping @Sendable () -> Void = {},
                onStorageFailure: @escaping @Sendable(String)->Void = { _ in },
                onTranscriptFailure: @escaping @Sendable(String)->Void = { _ in },
                onTranscript: @escaping @Sendable([TranscriptSegment])->Void = { _ in }) {
        self.transcriptionModel = transcriptionModel
        self.transcriptionEngine = transcriptionEngine ?? (transcriptionModel == nil ? nil : .whisper)
        self.fileFormat = fileFormat
        self.clockReference = clockReference; self.onCaptureRun = onCaptureRun
        self.store = store; self.sessionID = sessionID; self.deviceID = deviceID
        self.originHostSeconds = originHostSeconds; self.minimumOffsetMS = minimumOffsetMS
        self.capacity = max(1,capacity); self.queue = DispatchQueue(label: "local.my-recorder.writer.\(sessionID)",qos: .userInitiated)
        self.onCommit = onCommit; self.onOpusFallback = onOpusFallback; self.onStorageFailure = onStorageFailure
        self.onTranscriptFailure = onTranscriptFailure; self.onTranscript = onTranscript
    }
    /// false means the caller must stop capture. No buffer is silently dropped.
    @discardableResult public func offer(_ frame: CapturedAudioFrame) -> Bool {
        gate.lock()
        guard accepting, queuedAudio < capacity else { gate.unlock(); return false }
        queuedAudio += 1
        // Enqueue while holding the ingress gate so finish cannot overtake an accepted buffer.
        queue.async { [self] in
            defer { gate.lock(); queuedAudio -= 1; gate.unlock() }
            guard !storageFailed else { return }
            do { try consume(frame) }
            catch { failStorage("음원 저장 또는 입력 시간 검증에 실패했습니다. 저장된 구간은 유지됩니다.") }
        }
        gate.unlock()
        return true
    }
    public func markCaptureInterrupted() {
        gate.lock(); captureInterrupted = true; accepting = false; gate.unlock()
    }
    private func consume(_ frame: CapturedAudioFrame) throws {
        guard !frame.samples.isEmpty, frame.samples.count <= 8_192, frame.samples.allSatisfy(\.isFinite),
              frame.sampleRate.isFinite, (8_000...192_000).contains(frame.sampleRate), frame.sampleRate.rounded() == frame.sampleRate,
              frame.hostTimeSeconds.isFinite, originHostSeconds.isFinite else { throw RecorderError.invalid("Capture frame") }
        let rate = Int(frame.sampleRate)
        if let sampleRate, sampleRate != rate { throw RecorderError.invalid("Sample rate changed during capture") }
        if let firstHost {
            let expected = firstHost + Double(framePosition) / Double(rate)
            guard abs(frame.hostTimeSeconds - expected) <= 0.050 else { throw RecorderError.invalid("Capture clock discontinuity") }
        } else {
            guard frame.hostTimeSeconds >= originHostSeconds - 0.05 else { throw RecorderError.invalid("Capture time predates session") }
            firstHost = frame.hostTimeSeconds; sampleRate = rate
            runOffsetMS = max(minimumOffsetMS, Int64(max(0, frame.hostTimeSeconds - originHostSeconds) * 1_000))
            mapper = StreamingTranscriptMapper(sessionID: sessionID, sourceRunID: sourceRunID, sessionOffsetMS: runOffsetMS)
            try store.recordCaptureRun(sessionID: sessionID,runID: runID,deviceID: deviceID,sampleRate: rate,offsetMS: runOffsetMS,
                wallClockStart: try clockReference.date(forHostSeconds: frame.hostTimeSeconds))
            if transcriptionEngine == .appleSpeech {
                try store.recordTranscriptionEngine(sessionID: sessionID, sourceRunID: sourceRunID,
                    engineID: "apple-speech-analyzer", modelID: "ko-KR", modelSHA256: nil, offsetMS: runOffsetMS)
            } else if let model = transcriptionModel {
                try store.recordTranscriptionModel(sessionID: sessionID, sourceRunID: sourceRunID,
                    modelID: model.rawValue, modelSHA256: model.sha256, offsetMS: runOffsetMS)
            }
            onCaptureRun()
        }
        meter.accept(frame.samples)
        pending.append(contentsOf: frame.samples.map { sample in Int16((max(-1, min(1, sample)) * 32_767).rounded()) })
        framePosition += Int64(frame.samples.count)
        while pending.count >= rate * 2 { try commit(count: rate * 2) }
    }
    private func commit(count: Int) throws {
        guard let rate = sampleRate, count > 0 else { return }
        // Check available capacity each chunk; a failed disk query is an error, not permission to keep claiming success.
        let space = try FileManager.default.attributesOfFileSystem(forPath: store.root.path)
        guard let free = space[.systemFreeSize] as? NSNumber, free.int64Value >= 32 * 1_024 * 1_024 else {
            throw RecorderError.database("Low disk capacity")
        }
        let chunk = try store.appendAudio(sessionID: sessionID,captureRunID: runID,sampleStart: committedFrames,
            sessionStartMS: runOffsetMS + committedFrames * 1_000 / Int64(rate),samples: Array(pending.prefix(count)),sampleRate: rate,
            recordedAt: try clockReference.date(forHostSeconds: (firstHost ?? originHostSeconds) + Double(committedFrames) / Double(rate)),
            format: fileFormat)
        if fileFormat == .opus, chunk.verifiedAudioFormat == .wav {
            fileFormat = .wav
            onOpusFallback()
        }
        pending.removeFirst(count); committedFrames += Int64(count)
        onCommit(chunk)
    }
    private func failStorage(_ message: String) {
        guard !storageFailed else { return }; storageFailed = true
        gate.lock(); accepting = false; gate.unlock()
        onStorageFailure(message)
    }
    public func receiveTranscript(_ update: LocalSpeechUpdate) {
        gate.lock()
        guard !transcriptIngressFailed else { gate.unlock(); return }
        guard queuedTranscripts < capacity else { gate.unlock(); markTranscriptionFailed(); onTranscriptFailure("전사 저장 대기가 가득 찼습니다. 녹음은 계속됩니다."); return }
        queuedTranscripts += 1
        queue.async { [self] in
            defer { gate.lock(); queuedTranscripts -= 1; gate.unlock() }
            guard !transcriptFailed else { return }
            do {
                guard let mapper, let firstHost else { throw RecorderError.invalid("Transcript preceded audio") }
                let changes = try mapper.apply(startMS: update.startMS,endMS: update.endMS,text: update.text,isFinal: update.isFinal).map { segment in
                    let source = TranscriptSourceReference(sessionID: sessionID, sourceRunID: sourceRunID,
                        segmentID: segment.id, revision: segment.revision, startMS: segment.startMS, endMS: segment.endMS,
                        recordedAt: try clockReference.date(forHostSeconds: firstHost + Double(segment.startMS - runOffsetMS) / 1_000))
                    return TranscriptSegment(id: segment.id, sessionID: segment.sessionID, sourceRunID: segment.sourceRunID,
                        revision: segment.revision, orderKey: segment.orderKey, startMS: segment.startMS, endMS: segment.endMS,
                        text: segment.text, state: segment.state, replaces: segment.replaces, speaker: segment.speaker, source: source)
                }
                if !changes.isEmpty {
                    _ = try store.applyTranscripts(changes)
                    onTranscript(changes)
                }
            } catch {
                transcriptFailed = true
                gate.lock(); transcriptIngressFailed = true; gate.unlock()
                try? store.setTranscriptionFailure(sessionID)
                onTranscriptFailure("전사 구간 저장에 실패했습니다. 녹음은 계속됩니다.")
            }
        }
        gate.unlock()
    }
    public func markTranscriptionFailed() {
        gate.lock()
        guard !transcriptIngressFailed else { gate.unlock(); return }
        transcriptIngressFailed = true
        gate.unlock()
        queue.async { [self] in
            transcriptFailed = true
            do { try store.setTranscriptionFailure(sessionID) }
            catch { onTranscriptFailure("전사 실패 상태를 기록하지 못했습니다. 저장 공간을 확인하세요.") }
        }
    }
    /// Capture must be stopped first. Drains accepted frames and saves the final short chunk.
    public func finishAudio(atMS: Int64,to state: CaptureState) async throws {
        try await withCheckedThrowingContinuation { continuation in
            gate.lock(); accepting = false
            queue.async { [self] in
                do {
                    if !storageFailed {
                        do { try commit(count: pending.count) }
                        catch { failStorage("마지막 음원 구간을 저장하지 못했습니다.") }
                    }
                    let safeEnd = runOffsetMS + committedFrames * 1_000 / Int64(sampleRate ?? 1)
                    gate.lock(); let interrupted = captureInterrupted; gate.unlock()
                    try store.transition(sessionID,to: storageFailed || interrupted ? .interrupted : state,atMS: max(atMS,safeEnd))
                    if storageFailed { throw RecorderError.database("Recording stopped after storage failure") }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
            gate.unlock()
        }
    }
    /// Called after the transcription engine finishes, so every final result has already been enqueued.
    public func finishTranscription(processed: Bool) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    if processed && !transcriptFailed { try store.markTranscriptionProcessed(sessionID) }
                    _ = try store.exportSnapshot(sessionID)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    public func exportCurrent() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do { continuation.resume(returning: try store.exportSnapshot(sessionID)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}
