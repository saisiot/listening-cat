import Foundation

/// A run keeps the engine selected at its start. Audio capture remains independent.
public final class RecordingSpeechStream: Sendable {
    private enum Backend: Sendable {
        case whisper(WhisperSpeechStream)
        case apple(LocalSpeechStream)
    }
    private let backend: Backend
    public let name: String
    public init(engine: TranscriptionEngine, model: WhisperModel) {
        name = engine.displayName(model: model)
        switch engine {
        case .whisper: backend = .whisper(WhisperSpeechStream(model: model))
        case .appleSpeech: backend = .apple(LocalSpeechStream())
        }
    }
    public var status: String {
        switch backend {
        case .whisper(let stream): "\(name) · 전사 대기 \(stream.pendingMS / 1000)초"
        case .apple: "\(name) · 한국어 실시간 전사 중"
        }
    }
    public func start(sampleRate: Double, onResult: @escaping @Sendable (LocalSpeechUpdate) -> Void,
                      onFailure: @escaping @Sendable (String) -> Void) async throws {
        switch backend {
        case .whisper(let stream): try await stream.start(sampleRate: sampleRate, onResult: onResult, onFailure: onFailure)
        case .apple(let stream): try await stream.start(sampleRate: sampleRate, onResult: onResult, onFailure: onFailure)
        }
    }
    @discardableResult public func offer(samples: [Float]) -> Bool {
        switch backend {
        case .whisper(let stream): stream.offer(samples: samples)
        case .apple(let stream): stream.offer(samples: samples)
        }
    }
    public func finish() async throws {
        switch backend {
        case .whisper(let stream): try await stream.finish()
        case .apple(let stream): try await stream.finish()
        }
    }
    public func cancel() async {
        switch backend {
        case .whisper(let stream): await stream.cancel()
        case .apple(let stream): await stream.cancel()
        }
    }
}
