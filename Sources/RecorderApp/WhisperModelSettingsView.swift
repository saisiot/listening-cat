import SwiftUI
import RecorderCapture

@MainActor struct WhisperModelSettingsView: View {
    @ObservedObject var model: CaptureSessionController
    @State private var installedModels = WhisperModel.allCases.filter(\.isInstalled)
    @State private var preparationAttempted = false
    private var canChange: Bool { model.canChangeTranscriptionEngine }
    private let accent = RecorderStyle.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("음성 인식 엔진").font(.title3.weight(.semibold))
                Text("녹음·오디오 가져오기·받아쓰기에 함께 사용합니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Picker("전사 엔진", selection: Binding(
                get: { model.transcriptionEngine },
                set: { model.selectTranscriptionEngine($0) }
            )) {
                ForEach(TranscriptionEngine.allCases) { engine in Text(engine.name).tag(engine) }
            }.pickerStyle(.segmented).disabled(!canChange)
                .accessibilityIdentifier("transcription-engine-picker")
            if model.transcriptionEngine == .appleSpeech {
                appleModel
            } else {
            VStack(spacing: 0) {
                ForEach(WhisperModel.allCases) { option in
                    modelRow(option)
                    if option != WhisperModel.allCases.last { Divider().padding(.leading, 38) }
                }
            }
            .padding(.horizontal, 14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.07)) }
            }
            if model.preparingTranscriptionModel {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("선택한 모델 준비 중").font(.callout)
                    Spacer()
                    Button("취소") { model.cancelModelPreparation() }
                }
            } else if preparationAttempted {
                Text(model.speechText).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !canChange && !model.preparingTranscriptionModel {
                Label("모델은 녹음과 진행 중 작업이 끝난 뒤 변경할 수 있습니다.", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Label("이 Mac에서 처리 · 오디오를 서버로 보내지 않음", systemImage: "desktopcomputer")
                .font(.callout).foregroundStyle(.secondary)
            DisclosureGroup("전사 처리 안내") {
                Text(model.transcriptionEngine == .whisper
                     ? "Whisper는 약 6~25초 단위로 전사하며, 종료할 때 남은 구간을 마무리합니다. 설치된 모델의 ‘확인’은 파일의 무결성을 검사합니다. 엔진·모델을 변경해도 기존 전사록은 바뀌지 않습니다."
                     : "Apple SpeechAnalyzer는 macOS의 한국어 모델로 실시간 전사합니다. 모델 파일은 macOS가 관리합니다. 엔진을 변경해도 기존 전사록은 바뀌지 않으며, 준비 실패 시 다른 엔진으로 자동 전환하지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
            }.font(.callout)
        }
        .onAppear { refreshInstalledModels() }
        .task(id: model.transcriptionEngine) {
            if model.transcriptionEngine == .appleSpeech { await model.refreshAppleSpeechAvailability() }
        }
        .onChange(of: model.transcriptionEngine) { _, _ in preparationAttempted = false }
        .onChange(of: model.whisperModelInstalled) { _, _ in refreshInstalledModels() }
        .onChange(of: model.preparingTranscriptionModel) { _, downloading in
            if !downloading { refreshInstalledModels() }
        }
        .accessibilityIdentifier("whisper-model-settings")
    }

    private var appleModel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "apple.logo").font(.system(size: 26))
                VStack(alignment: .leading, spacing: 5) {
                    Text("Apple SpeechAnalyzer").font(.headline)
                    Text("한국어 · 이 Mac에서 전사").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text("선택됨").font(.caption.weight(.medium)).foregroundStyle(accent)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(accent.opacity(0.1), in: Capsule())
            }
            Divider()
            HStack(spacing: 12) {
                Text(model.appleSpeechAvailability.description)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if model.appleSpeechAvailability == .checking {
                    ProgressView().controlSize(.small)
                } else {
                    Button("상태 확인") {
                        Task { await model.refreshAppleSpeechAvailability() }
                    }.disabled(!canChange)
                }
            }
            if model.appleSpeechAvailability == .needsVerification {
                Text("연결 오류도 모델 상태 확인 실패로 나타날 수 있습니다. 상태를 다시 확인하고, 처음 사용하거나 모델이 준비되지 않았다면 아래 버튼으로 준비해 주세요.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.appleSpeechAvailability != .ready {
                Button("한국어 모델 준비") {
                    preparationAttempted = true
                    Task { await model.prepareModel() }
                }.disabled(!canChange || model.appleSpeechAvailability == .checking || model.appleSpeechAvailability == .unavailable)
            }
            Text("‘한국어 모델 준비’를 누르면 필요한 모델을 Apple에서 다운로드할 수 있습니다. ‘상태 확인’은 다운로드하지 않습니다. 녹음 음원은 외부로 보내지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.07)) }
        .accessibilityIdentifier("apple-speech-model-settings")
    }

    private func modelRow(_ option: WhisperModel) -> some View {
        let selected = option == model.whisperModel
        let installed = installedModels.contains(option)
        return HStack(spacing: 12) {
            Button { model.selectWhisperModel(option) } label: {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17)).foregroundStyle(selected ? accent : .secondary)
            }
            .buttonStyle(.plain).disabled(!canChange)
            .accessibilityLabel("\(option.name) 선택")
            VStack(alignment: .leading, spacing: 4) {
                Text(option.name).font(.body.weight(selected ? .medium : .regular))
                Text("\(option.sizeLabel) · \(installed ? "설치됨" : "다운로드 필요")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if selected && installed {
                Text("사용 중").font(.caption.weight(.medium)).foregroundStyle(accent)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(accent.opacity(0.1), in: Capsule())
                Button("확인") { prepare(option) }.font(.caption).disabled(!canChange)
            } else {
                Button(installed ? "사용하기" : "다운로드") {
                    if installed { model.selectWhisperModel(option) }
                    else { prepare(option) }
                }.disabled(!canChange)
            }
        }
        .padding(.vertical, 15)
        .accessibilityElement(children: .contain)
    }
    private func refreshInstalledModels() { installedModels = WhisperModel.allCases.filter(\.isInstalled) }
    private func prepare(_ option: WhisperModel) {
        guard canChange else { return }
        model.selectWhisperModel(option)
        preparationAttempted = true
        Task { await model.prepareModel() }
    }
}
