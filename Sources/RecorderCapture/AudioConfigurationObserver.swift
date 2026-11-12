import AVFoundation
import Foundation

/// A notification can be queued while CurrentDevice is being selected and arrive
/// after start. Inspect the current input and engine instead of treating it as a failure.
@MainActor
internal final class AudioConfigurationObserver {
    private let engine: AVAudioEngine
    private let validateInput: @MainActor () -> String?
    private let onFailure: @MainActor (String) -> Void
    private var observer: NSObjectProtocol?
    private var active = true
    private var failed = false

    init(engine: AVAudioEngine, validateInput: @escaping @MainActor () -> String?,
         onFailure: @escaping @MainActor (String) -> Void) {
        self.engine = engine; self.validateInput = validateInput; self.onFailure = onFailure
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { @Sendable [weak self] _ in
            // Never query or tear down the engine on its internal notification queue.
            Task { @MainActor [weak self] in self?.inspect() }
        }
    }

    isolated deinit { invalidate() }

    func invalidate() {
        active = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    private func inspect() {
        guard active, !failed else { return }
        let failure = validateInput() ?? (engine.isRunning ? nil : "오디오 엔진이 입력 구성 변경으로 멈췄습니다. 입력 확인을 다시 시작해 주세요.")
        if let failure { failed = true; onFailure(failure) }
    }
}
