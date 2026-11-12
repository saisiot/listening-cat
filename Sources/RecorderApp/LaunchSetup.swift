import AppKit
import AVFoundation
import SwiftUI
import RecorderCapture

/// Owned by the real app entry point, never by a preview or capture controller.
@MainActor final class LaunchPermissions: ObservableObject {
    @Published private(set) var microphoneGranted = false
    @Published private(set) var checked = false
    private var checking = false
    private var microphoneAttempted = false
    private var accessibilityAttempted = false
    private let microphoneStatus: () -> AVAuthorizationStatus
    private let requestMicrophone: () async -> Bool
    private let openMicrophoneSettings: () -> Void

    init(microphoneStatus: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
         requestMicrophone: @escaping () async -> Bool = { await MicrophoneInput.requestPermission() },
         openMicrophoneSettings: @escaping () -> Void = {
             if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                 NSWorkspace.shared.open(url)
             }
         }) {
        self.microphoneStatus = microphoneStatus
        self.requestMicrophone = requestMicrophone
        self.openMicrophoneSettings = openMicrophoneSettings
    }

    func prepare(model: CaptureSessionController, dictation: QuickDictation) async {
        guard model.canManageRecords, !checking else { return }
        checking = true
        defer { checking = false }
        microphoneGranted = microphoneStatus() == .authorized
        if !microphoneAttempted {
            microphoneAttempted = true // Window tasks and activation callbacks may overlap.
            if microphoneStatus() == .notDetermined {
                _ = await requestMicrophone()
                microphoneGranted = microphoneStatus() == .authorized
            } else if !microphoneGranted {
                openMicrophoneSettings()
            }
        }
        checked = true
        guard !Task.isCancelled, model.canManageRecords else { return }
        model.refreshDevices()
        dictation.refreshAccessibility()
        // Finish the microphone step before navigating to another privacy pane.
        guard microphoneGranted, dictation.enabled, dictation.automaticallyRequestPermission,
              !accessibilityAttempted else { return }
        accessibilityAttempted = true
        dictation.requestAccessibility()
    }

    func showMicrophoneSettings() { openMicrophoneSettings() }
}

@MainActor struct LaunchPermissionNotice: View {
    @ObservedObject var permissions: LaunchPermissions
    @ObservedObject var dictation: QuickDictation
    var body: some View {
        if permissions.checked && !permissions.microphoneGranted {
            HStack {
                Label("마이크 권한을 허용하면 녹음과 받아쓰기를 사용할 수 있어요.", systemImage: "mic.badge.xmark")
                Spacer()
                Button("권한 설정 열기") { permissions.showMicrophoneSettings() }
            }
            .font(.callout).padding(12).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 28).padding(.bottom, 10)
        } else if permissions.checked && dictation.enabled && !dictation.accessibilityGranted {
            HStack {
                Label("커서에 바로 입력하려면 손쉬운 사용에서 이 앱을 켜주세요.", systemImage: "hand.point.up.left")
                Spacer()
                Button("자동 입력 권한") { dictation.requestAccessibility() }
            }
            .font(.callout).padding(12).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 28).padding(.bottom, 10)
        }
    }
}

/// An inline speech bubble: visible for saved records too, without stealing focus.
@MainActor struct MicrophoneSelectionHint: View {
    @ObservedObject var model: CaptureSessionController
    var body: some View {
        if model.ready && !model.isActive && !model.devices.contains(where: { $0.id == model.selectedDeviceID }) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bubble.left.fill").font(.title2).foregroundStyle(RecorderStyle.accent)
                VStack(alignment: .leading, spacing: 8) {
                    Text("어떤 마이크로 들을까요?").font(.callout.weight(.semibold))
                    Text(model.devices.isEmpty ? "마이크를 연결하고 새로고침해 주세요." : "녹음과 받아쓰기에 사용할 마이크를 선택해 주세요. 다음에도 기억할게요.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Picker("마이크", selection: Binding(get: { model.selectedDeviceID }, set: { model.selectInputDevice($0) })) {
                            Text("마이크 선택…").tag("")
                            ForEach(model.devices) { device in Text(device.name).tag(device.id) }
                        }
                        .labelsHidden().accessibilityLabel("사용할 마이크")
                        Button("새로고침", systemImage: "arrow.clockwise") { model.refreshDevices() }
                            .labelStyle(.iconOnly)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(RecorderStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(RecorderStyle.accent.opacity(0.2)))
            .padding(.horizontal, 28).padding(.bottom, 12)
            .accessibilityIdentifier("microphone-selection-hint")
        }
    }
}
