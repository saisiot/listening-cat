import SwiftUI
import RecorderCapture
import RecorderCore

// Shared only for routing an existing Settings window; recording preferences remain
// owned by CaptureSessionController and QuickDictation.
enum RecorderSettingsTab: String, CaseIterable, Identifiable {
    case general = "일반"
    case dictation = "받아쓰기"
    case models = "모델"
    var id: String { rawValue }
}
@MainActor final class RecorderSettingsNavigation: ObservableObject {
    static let shared = RecorderSettingsNavigation()
    @Published var tab: RecorderSettingsTab = .general
}

@MainActor struct RecorderSettingsView: View {
    @ObservedObject var model: CaptureSessionController
    var dictation: QuickDictation?
    var setOverlayVisible: @MainActor (Bool) -> Void
    @ObservedObject private var navigation: RecorderSettingsNavigation
    private let accent = RecorderStyle.accent

    init(model: CaptureSessionController, dictation: QuickDictation?,
         setOverlayVisible: @escaping @MainActor (Bool) -> Void,
         navigation: RecorderSettingsNavigation = .shared) {
        self.model = model; self.dictation = dictation
        self.setOverlayVisible = setOverlayVisible; self.navigation = navigation
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("설정 분류", selection: $navigation.tab) {
                ForEach(RecorderSettingsTab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 310)
            .padding(.vertical, 20)
            Divider()
            ScrollView {
                Group {
                    switch navigation.tab {
                    case .general: generalSettings
                    case .dictation:
                        if let dictation { DictationSettingsView(dictation: dictation) }
                        else { ContentUnavailableView("받아쓰기 준비 중", systemImage: "mic", description: Text("녹음 창을 열어 앱 준비를 마쳐 주세요.")) }
                    case .models: WhisperModelSettingsView(model: model)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(28)
            }
        }
        .frame(width: 600, height: 565)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .accessibilityIdentifier("recorder-settings")
    }

    private var inputsLocked: Bool { model.busy || model.captureState == .recording || model.previewing }
    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("녹음 입력").font(.title3.weight(.semibold))
                Text("다음 녹음에 사용할 소리와 마이크를 선택합니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 16) {
                Picker("녹음 방식", selection: $model.recordingMode) {
                    ForEach(RecordingMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                HStack(spacing: 12) {
                    Picker("마이크", selection: Binding(get: { model.selectedDeviceID }, set: { model.selectInputDevice($0) })) {
                        Text(model.devices.isEmpty ? "장치 없음" : "입력 장치를 선택하세요").tag("")
                        ForEach(model.devices) { device in Text(device.name).tag(device.id) }
                    }
                    Button { model.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                        .help("입력 장치 새로고침").accessibilityLabel("입력 장치 새로고침")
                }
            }.disabled(inputsLocked)
            HStack(spacing: 16) {
                if model.previewing {
                    Button("마이크 확인 종료") { model.stopPreview() }
                } else {
                    Button("마이크 확인") { Task { await model.previewInput() } }
                        .disabled(!model.ready || model.busy || model.captureState == .recording || model.selectedDeviceID.isEmpty)
                }
                MicrophonePreviewMeter(amplitude: model.level, clipped: model.clipped, active: model.previewing)
                Text(model.previewing ? "입력 확인 중" : "대기").font(.caption).foregroundStyle(.secondary)
            }
            if model.preparing {
                HStack {
                    Text(model.phase).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("준비 취소") { model.cancelPreparation() }
                }
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.recordingMode == .onlineMeeting {
                Text("내 마이크와 Mac에서 재생되는 소리를 함께 녹음합니다. 다른 앱의 알림·음악도 포함되므로 이어폰 사용을 권장합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("시스템 오디오 권한 안내") {
                    Text("처음 시작할 때 macOS의 화면 및 시스템 오디오 녹음 권한을 허용하세요. 화면 영상은 저장하지 않습니다. 회의 앱의 음소거와 이 앱의 마이크 녹음은 별개입니다.")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                }.font(.callout)
            }
            Divider()
            Toggle("화면 아래에 실시간 자막 표시", isOn: Binding(
                get: { model.overlayVisible },
                set: { model.overlayVisible = $0; setOverlayVisible($0) }
            ))
            Text("자막은 화면 공유에 보일 수 있습니다.").font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("새 녹음 분류") {
                VStack(spacing: 10) {
                    TextField("업체 (선택)", text: $model.companyID)
                    TextField("프로젝트 (선택)", text: $model.projectID)
                }.textFieldStyle(.roundedBorder).padding(.top, 8)
                    .disabled(model.captureState != nil || model.busy)
                if model.captureState != nil {
                    Text("새 녹음을 준비할 때 분류를 지정할 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.font(.callout)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Picker("녹음 파일 형식", selection: Binding(
                    get: { model.recordingFileFormat },
                    set: { model.selectRecordingFileFormat($0) }
                )) {
                    Text("Opus (기본)").tag(RecordingFileFormat.opus)
                    Text("WAV").tag(RecordingFileFormat.wav)
                }
                .disabled(!model.canChangeRecordingFileFormat)
                Text("다음 녹음부터 적용합니다. Opus는 손실 압축으로 용량을 줄이고, WAV는 압축 없이 저장합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Label("음원과 전사는 이 Mac에 보관", systemImage: "internaldrive")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("저장 폴더 열기") { model.revealStorage() }
            }
        }
    }
}

/// A direct level fill avoids the native progress indicator's interpolation.
/// The audio meter publishes every 50ms; the view adds no animation or smoothing.
struct MicrophonePreviewMeter: View {
    let amplitude: Float
    let clipped: Bool
    let active: Bool
    private var fraction: Float { active ? InputLevelScale.fraction(amplitude) : 0 }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                Capsule().fill(clipped && active ? Color.red : RecorderStyle.accent)
                    .frame(width: geometry.size.width * CGFloat(fraction))
            }
        }
        .frame(height: 8)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("마이크 입력 수준")
        .accessibilityValue(!active ? "입력 대기" : clipped ? "입력 과다" : "\(Int(fraction * 100))퍼센트")
    }
}
