import AppKit
import Combine
import RecorderCapture
import SwiftUI

/// Only this label observes the 0.8-second pulse; recorder controls do not.
@MainActor struct RecordingMenuBarLabel: View {
    @StateObject private var animation: ListeningCatAnimation

    init(model: CaptureSessionController, dictation: QuickDictation) {
        _animation = StateObject(wrappedValue: ListeningCatAnimation(model: model, dictation: dictation))
    }

    var body: some View {
        MenuBarCatIcon(showHeadphones: animation.showsHeadphones, red: animation.redPhase)
            .accessibilityLabel(animation.state == .listening ? "낮말은고양이가듣고 · 듣는 중"
                : animation.state == .paused ? "낮말은고양이가듣고 · 녹음 일시정지" : "낮말은고양이가듣고")
    }
}

@MainActor final class ListeningCatAnimation: ObservableObject {
    enum State { case idle, paused, listening }
    static let pulseInterval: TimeInterval = 0.8
    @Published private(set) var state: State = .idle
    @Published private(set) var redPhase = false
    var listening: Bool { state == .listening }
    var showsHeadphones: Bool { state != .idle }
    var isAnimating: Bool { timer != nil }
    private var timer: Timer?
    private var playbackID = UUID()
    private var subscriptions = Set<AnyCancellable>()
    private var reduceMotion: Bool

    init(model: CaptureSessionController, dictation: QuickDictation, reduceMotion: Bool? = nil) {
        self.reduceMotion = reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        model.$captureState.combineLatest(dictation.$phase)
            .map { state, phase -> State in
                if state == .recording || phase == .listening { return .listening }
                return state == .paused ? .paused : .idle
            }
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self, self.state != state else { return }
                self.state = state
                self.updatePlayback()
            }
            .store(in: &subscriptions)
        if reduceMotion == nil {
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                .sink { [weak self] _ in
                    Task { @MainActor in
                        self?.setReducedMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                    }
                }.store(in: &subscriptions)
        }
    }

    isolated deinit { timer?.invalidate() }

    func setReducedMotion(_ value: Bool) {
        guard reduceMotion != value else { return }
        reduceMotion = value
        updatePlayback()
    }

    private func updatePlayback() {
        timer?.invalidate(); timer = nil
        playbackID = UUID()
        redPhase = listening
        guard listening && !reduceMotion else { return }
        let run = playbackID
        let timer = Timer(timeInterval: Self.pulseInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackID == run, self.isAnimating, self.listening, !self.reduceMotion else { return }
                self.redPhase.toggle()
            }
        }
        timer.tolerance = 0.04
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}
