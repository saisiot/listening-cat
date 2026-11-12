import Foundation
import RecorderCore

/// A local-only, five-minute dictation session. Apple streams PCM directly to
/// SpeechAnalyzer; Whisper keeps its existing bounded in-memory input adapter.
/// Neither backend creates a recording, opens a microphone, or downloads a model.
public final class DictationSession: @unchecked Sendable {
    private enum Backend {
        case whisper(WhisperDictationSession)
        case apple(any AppleDictationStreaming)
    }
    private enum State { case created, starting, listening, finishing, completed, cancelled, failed }
    private let lock = NSLock()
    private let backend: Backend
    private let sampleRate: Double
    public let engineName: String
    private var state: State = .created
    private var capturedSamples = 0
    private let mapper = StreamingTranscriptMapper(sessionID: UUID(), sourceRunID: UUID(), sessionOffsetMS: 0)
    private var segments: [UUID: TranscriptSegment] = [:]

    public var duration: Double { lock.withLock { Double(capturedSamples) / sampleRate } }

    public init(engine: TranscriptionEngine, model: WhisperModel, sampleRate: Double) throws {
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { throw DictationSessionError.input }
        self.sampleRate = sampleRate
        engineName = engine.displayName(model: model)
        switch engine {
        case .whisper: backend = .whisper(try WhisperDictationSession(sampleRate: sampleRate, model: model.location))
        case .appleSpeech: backend = .apple(RecoveringAppleDictationStream())
        }
    }

    /// Injectable stream keeps lifecycle/revision tests independent of OS assets and audio devices.
    internal init(sampleRate: Double, appleStream: any AppleDictationStreaming) throws {
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { throw DictationSessionError.input }
        self.sampleRate = sampleRate; backend = .apple(appleStream)
        engineName = TranscriptionEngine.appleSpeech.name
    }

    public func start(onFailure: @escaping @Sendable (String) -> Void,
                      onRetry: @escaping @Sendable () -> Void = {}) async throws {
        try lock.withLock {
            guard state == .created else { throw CancellationError() }
            state = .starting
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                if case .apple(let stream) = backend {
                    try await stream.start(sampleRate: sampleRate, onResult: { [weak self] update in
                        guard let self else { return }
                        do { try self.receive(update) }
                        catch {
                            if self.fail() { onFailure("Apple 받아쓰기 결과를 처리하지 못했습니다. 다시 시도하세요.") }
                        }
                    }, onFailure: { [weak self] _ in
                        if self?.fail() == true { onFailure("Apple 받아쓰기가 중단됐습니다. 다시 시도하세요.") }
                    }, onRetry: onRetry)
                }
                try Task.checkCancellation()
                try lock.withLock {
                    guard state == .starting else { throw CancellationError() }
                    state = .listening
                }
            } onCancel: { self.cancel() }
        } catch {
            let cancelled = Task.isCancelled || lock.withLock { state == .cancelled }
            cancel()
            if cancelled || error is CancellationError { throw CancellationError() }
            if let failure = error as? AppleSpeechFailure { throw failure }
            throw DictationSessionError.preparation
        }
    }

    @discardableResult public func offer(_ frame: CapturedAudioFrame) -> Bool {
        let accept = lock.withLock {
            guard state == .listening else { return false }
            guard frame.sampleRate == sampleRate, !frame.samples.isEmpty,
                  frame.samples.allSatisfy(\.isFinite),
                  frame.samples.count <= Int(sampleRate * 300) - capturedSamples else {
                state = .failed; return false
            }
            capturedSamples += frame.samples.count
            return true
        }
        guard accept else { return false }
        let offered: Bool
        switch backend {
        case .whisper(let session): offered = session.offer(frame)
        case .apple(let stream): offered = stream.offer(samples: frame.samples)
        }
        if !offered { _ = fail() }
        return offered
    }

    public func finish() async throws -> String {
        try lock.withLock {
            guard state == .listening else { throw DictationSessionError.input }
            state = .finishing
        }
        do {
            return try await withTaskCancellationHandler {
                let text: String
                switch backend {
                case .whisper(let session): text = try await session.finish()
                case .apple(let stream):
                    try await stream.finish()
                    text = try lock.withLock {
                        // Finalization must not silently deliver only part of the utterance.
                        guard !segments.values.contains(where: { $0.state == .partial && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                            throw DictationSessionError.incomplete
                        }
                        return segments.values.filter { $0.state == .final }
                            .sorted { ($0.startMS, $0.endMS) < ($1.startMS, $1.endMS) }
                            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }.joined(separator: " ")
                    }
                }
                try Task.checkCancellation()
                return try lock.withLock {
                    guard state == .finishing else { throw CancellationError() }
                    state = .completed; segments.removeAll()
                    return text
                }
            } onCancel: { self.cancel() }
        } catch {
            cancel()
            throw error
        }
    }

    public func cancel() {
        lock.withLock { state = .cancelled; segments.removeAll() }
        switch backend {
        case .whisper(let session): session.cancel()
        case .apple(let stream): Task { await stream.cancel() }
        }
    }

    private func receive(_ update: LocalSpeechUpdate) throws {
        try lock.withLock {
            guard state == .starting || state == .listening || state == .finishing else { return }
            for segment in try mapper.apply(startMS: update.startMS, endMS: update.endMS,
                text: update.text, isFinal: update.isFinal) { segments[segment.id] = segment }
        }
    }
    @discardableResult private func fail() -> Bool {
        lock.withLock {
            guard state == .starting || state == .listening || state == .finishing else { return false }
            state = .failed; segments.removeAll(); return true
        }
    }
}

internal protocol AppleDictationStreaming: Sendable {
    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws
    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void, onRetry: @escaping @Sendable () -> Void) async throws
    func offer(samples: [Float]) -> Bool
    func finish() async throws
    func cancel() async
}
extension AppleDictationStreaming {
    func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
               onFailure: @escaping @Sendable (String) -> Void, onRetry: @escaping @Sendable () -> Void) async throws {
        try await start(sampleRate: sampleRate, onResult: onResult, onFailure: onFailure)
    }
}
extension LocalSpeechStream: AppleDictationStreaming {}

public enum DictationSessionError: LocalizedError {
    case preparation, input, incomplete
    public var errorDescription: String? {
        switch self {
        case .preparation: "선택한 전사 엔진을 준비하지 못했습니다. 설정 → 모델에서 한국어 모델 준비를 확인하세요."
        case .input: "받아쓰기 입력이 중단됐거나 5분 제한을 넘었습니다."
        case .incomplete: "받아쓰기의 일부 문장을 확정하지 못했습니다. 다시 시도하세요."
        }
    }
}
