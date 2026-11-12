import Foundation

public enum TranscriptionEngine: String, CaseIterable, Identifiable, Sendable {
    case whisper, appleSpeech
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .whisper: "Whisper"
        case .appleSpeech: "Apple SpeechAnalyzer"
        }
    }
    public func displayName(model: WhisperModel) -> String {
        self == .whisper ? model.name : name
    }
}

public enum AppleSpeechAvailability: Sendable {
    case checking, ready, downloadRequired, needsVerification, unavailable
    /// Require both independent asset observations before claiming readiness.
    internal static func verified(localeInstalled: Bool, assetsInstalled: Bool) -> AppleSpeechAvailability {
        localeInstalled && assetsInstalled ? .ready : .needsVerification
    }

    public var description: String {
        switch self {
        case .checking: "한국어 모델 확인 중"
        case .ready: "한국어 모델 준비됨 · macOS 관리"
        case .downloadRequired: "한국어 모델 준비 필요 · macOS 관리"
        case .needsVerification: "한국어 모델·음성 서비스 상태 확인 필요"
        case .unavailable: "이 Mac에서 한국어 SpeechAnalyzer를 사용할 수 없음"
        }
    }
}
