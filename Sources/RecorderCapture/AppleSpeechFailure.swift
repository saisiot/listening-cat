import Foundation

/// Safe, actionable failures. Framework descriptions can contain recognized speech
/// or local paths, so neither those descriptions nor NSError.userInfo escape here.
public enum AppleSpeechFailure: Error, LocalizedError, Sendable, Equatable {
    case serviceUnavailable
    case modelStateUnknown
    case preparationTimedOut
    case unsupported
    case permissionDenied
    case preparationFailed

    public var canRetryPreparation: Bool {
        switch self {
        case .serviceUnavailable, .modelStateUnknown, .preparationTimedOut: true
        case .unsupported, .permissionDenied, .preparationFailed: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            "Apple 음성 서비스 연결이 끊겼습니다. 잠시 후 다시 시도하고, 계속되면 진행 중인 녹음을 마친 뒤 앱을 다시 실행해 주세요."
        case .modelStateUnknown:
            "Apple 한국어 모델 상태를 확인하지 못했습니다. 설정 → 모델에서 상태를 다시 확인해 주세요. 모델이 없거나 음성 서비스 연결이 불안정할 수 있습니다. 계속되면 진행 중인 녹음을 마친 뒤 앱을 다시 실행해 주세요."
        case .preparationTimedOut:
            "Apple 음성 서비스 준비 응답이 늦어 중단했습니다. 잠시 후 다시 시도하고, 계속되면 진행 중인 녹음을 마친 뒤 앱을 다시 실행해 주세요."
        case .unsupported:
            "이 Mac에서 Apple 한국어 음성 인식을 사용할 수 없습니다. macOS와 지원 언어를 확인해 주세요."
        case .permissionDenied:
            "Apple 음성 모델 또는 서비스에 접근할 권한이 없습니다. macOS의 권한과 계정 상태를 확인해 주세요."
        case .preparationFailed:
            "Apple 음성 인식을 준비하지 못했습니다. 설정 → 모델에서 상태를 확인해 주세요."
        }
    }

    /// Callers must preserve CancellationError before classifying a failure.
    public static func classify(error: any Error, fallback: AppleSpeechFailure = .preparationFailed) -> AppleSpeechFailure {
        if let failure = error as? AppleSpeechFailure { return failure }
        if error is AsyncDeadlineError { return .preparationTimedOut }
        var current = error as NSError
        var seen = Set<ObjectIdentifier>()
        // Bound nested provider errors, including an accidentally cyclic NSError chain.
        for _ in 0..<16 {
            guard seen.insert(ObjectIdentifier(current)).inserted else { break }
            if current.domain == NSCocoaErrorDomain {
                switch current.code {
                case NSXPCConnectionInterrupted, NSXPCConnectionInvalid:
                    return .serviceUnavailable
                case CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue:
                    return .permissionDenied
                default: break
                }
            }
            guard let nested = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = nested
        }
        return fallback
    }
}
