import AppKit

/// Coordinates one paste request without owning the clipboard or changing focus.
/// Runtime input is injected so tests never send keys to another application.
@MainActor enum DictationPasteDelivery {
    @MainActor struct Environment {
        var trusted: @MainActor () -> Bool
        var frontmostPID: @MainActor () -> pid_t?
        var modifiers: @MainActor () -> CGEventFlags
        var clipboardChangeCount: @MainActor () -> Int
        var isCurrent: @MainActor () -> Bool
        var postPaste: @MainActor (pid_t) -> Bool
        var wait: @MainActor () async throws -> Void
    }

    enum Outcome: Equatable {
        case requested, needsAccessibility, noTarget, targetChanged, modifiersHeld
        case clipboardChanged, eventCreationFailed, cancelled

        var message: String {
            switch self {
            case .requested:
                "클립보드에 보관 · 입력칸에 붙여넣기 요청됨"
            case .needsAccessibility:
                "복사 완료 · 자동 입력하려면 설정 → 받아쓰기에서 손쉬운 사용 권한을 허용하세요."
            case .noTarget:
                "복사 완료 · 다른 앱의 입력칸에서 Ctrl+Space로 시작하면 바로 입력할 수 있습니다."
            case .targetChanged:
                "입력 대상 앱이 바뀌어 자동 입력하지 않았습니다. 결과는 클립보드에 남아 있습니다."
            case .modifiersHeld:
                "보조키가 계속 눌려 있어 자동 입력하지 않았습니다. 키를 놓고 ⌘V로 붙여넣으세요."
            case .clipboardChanged:
                "클립보드 내용이 바뀌어 자동 입력하지 않았습니다. 받아쓰기 결과는 설정에서 다시 복사할 수 있습니다."
            case .eventCreationFailed:
                "자동 입력 요청을 만들지 못했습니다. 결과는 클립보드에 남아 있으니 ⌘V로 붙여넣으세요."
            case .cancelled:
                "자동 입력을 취소했습니다."
            }
        }
    }

    static func deliver(targetPID: pid_t?, ownPID: pid_t, expectedChangeCount: Int,
                        environment: Environment) async throws -> Outcome {
        let heldModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        // The runtime waits 50ms each time: at most 1.5 seconds to release Ctrl.
        // Every wake checks the destination, permission and clipboard again.
        for attempt in 0...30 {
            guard !Task.isCancelled, environment.isCurrent() else { return .cancelled }
            guard environment.trusted() else { return .needsAccessibility }
            guard let targetPID, targetPID != ownPID else { return .noTarget }
            guard environment.frontmostPID() == targetPID else { return .targetChanged }
            guard environment.clipboardChangeCount() == expectedChangeCount else { return .clipboardChanged }
            if environment.modifiers().intersection(heldModifiers).isEmpty {
                return environment.postPaste(targetPID) ? .requested : .eventCreationFailed
            }
            guard attempt < 30 else { return .modifiersHeld }
            do { try await environment.wait() }
            catch is CancellationError { return .cancelled }
        }
        return .modifiersHeld
    }
}
