import AVFoundation
import Foundation

/// File decoding uses the explicitly selected local engine; it never falls back.
public enum AudioFileTranscriber {
    public static func transcribe(
        url: URL,
        model: WhisperModel = .preferred,
        engine: TranscriptionEngine = .whisper,
        helper: URL? = nil,
        onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        if engine == .appleSpeech {
            try await AppleAudioFileTranscriber.transcribe(url: url, onResult: onResult, onProgress: onProgress)
            return
        }
        let callbacks = FileTranscriptionCallbacks(onResult: onResult, onProgress: onProgress)
        let worker = WhisperWorker(model: model.location, helper: helper)
        defer { callbacks.close(); worker.cancel() }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let audio = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let rate = audio.processingFormat.sampleRate
            let duration = Double(audio.length) / rate
            guard audio.length > 0, duration.isFinite, duration > 0,
                  (8_000...192_000).contains(rate), audio.processingFormat.channelCount > 0,
                  let input = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 8192) else {
                throw AudioFileTranscriptionError.invalidAudio
            }
            try worker.start()
            var chunker = WhisperAudioChunker(sampleRate: rate)
            func decode(_ chunk: (offset: Int64, samples: [Float])) throws {
                try Task.checkCancellation()
                let pcm = try WhisperDictationSession.resample(chunk.samples, from: rate)
                let result = try worker.decode(pcm)
                try Task.checkCancellation()
                let start = Int64(Double(chunk.offset) * 1000 / rate)
                let end = Int64(Double(chunk.offset + Int64(chunk.samples.count)) * 1000 / rate)
                for update in try result.updates(offsetMS: start, durationMS: end - start) { callbacks.receive(update) }
                callbacks.advance(seconds: Double(chunk.offset + Int64(chunk.samples.count)) / rate, duration: duration)
            }
            while audio.framePosition < audio.length {
                try Task.checkCancellation()
                try audio.read(into: input)
                guard input.frameLength > 0, let planes = input.floatChannelData else { throw AudioFileTranscriptionError.invalidAudio }
                let channels = Int(input.format.channelCount)
                var mono = [Float](repeating: 0, count: Int(input.frameLength))
                for i in mono.indices {
                    for c in 0..<channels { mono[i] += planes[c][i] / Float(channels) }
                }
                try chunker.append(mono)
                while let chunk = chunker.next(final: false) { try decode(chunk) }
            }
            while let chunk = chunker.next(final: true) { try decode(chunk) }
            try Task.checkCancellation()
            callbacks.advance(seconds: duration, duration: duration)
        }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel(); worker.cancel() }
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let error = error as? AudioFileTranscriptionError { throw error }
            if let error = error as? WhisperDictationError, case .missingModel = error { throw AudioFileTranscriptionError.modelNotInstalled }
            throw AudioFileTranscriptionError.processingFailed
        }
    }
}

internal enum AudioFileTranscriptionError: Error, LocalizedError, Sendable {
    case invalidAudio, unavailable, modelNotInstalled, timedOut, processingFailed
    var errorDescription: String? {
        switch self {
        case .invalidAudio: "읽을 수 있는 오디오가 없는 파일입니다."
        case .unavailable: "이 Mac에서 로컬 전사 엔진을 사용할 수 없습니다."
        case .modelNotInstalled: "설정에서 선택한 전사 엔진의 한국어 모델을 먼저 준비한 뒤 다시 가져오세요."
        case .timedOut: "전사 처리가 응답하지 않아 중단했습니다."
        case .processingFailed: "오디오 파일 전사를 완료하지 못했습니다."
        }
    }
}

/// Serializes delivery, suppresses callbacks after cancellation/timeout, and keeps
/// progress monotonic even when engine results arrive behind a newer boundary.
internal final class FileTranscriptionCallbacks: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var finalizing = false
    private var fraction = 0.0
    private let onResult: @Sendable (LocalSpeechUpdate) -> Void
    private let onProgress: @Sendable (Double) -> Void
    init(onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
         onProgress: @escaping @Sendable (Double) -> Void) {
        self.onResult = onResult; self.onProgress = onProgress
    }
    var isFinalizing: Bool { lock.withLock { finalizing } }
    func beginFinalization() { lock.withLock { finalizing = true } }
    func close() { lock.withLock { active = false } }
    func receive(_ result: LocalSpeechUpdate) {
        lock.withLock { if active { onResult(result) } }
    }
    func advance(seconds: Double, duration: Double) {
        lock.withLock {
            guard active, seconds.isFinite, duration.isFinite, duration > 0 else { return }
            let next = min(0.99, max(0, seconds / duration))
            guard next > fraction else { return }
            fraction = next
            onProgress(next)
        }
    }
}
