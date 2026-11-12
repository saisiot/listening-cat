import AppKit
import SwiftUI
import UniformTypeIdentifiers
import RecorderCapture

@MainActor func chooseAudioFile(for model: CaptureSessionController) {
    guard model.canImportAudio else { return }
    let panel = NSOpenPanel()
    panel.title = "전사할 오디오 파일 가져오기"
    panel.message = "파일을 새 기록으로 저장하고 한국어 전사록을 만듭니다."
    panel.prompt = "가져와서 전사"
    panel.allowedContentTypes = [.audio]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.begin { response in
        guard response == .OK, let url = panel.url else { return }
        Task { @MainActor in await model.importAudio(from: url) }
    }
}

struct AudioImportProgressView: View {
    let status: AudioImportStatus
    var cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: status.percent == 100 ? "checkmark.circle.fill" : "waveform")
                    .foregroundStyle(status.percent == 100 ? .green : .accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(status.message).font(.callout.weight(.semibold))
                    Text(status.filename).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Text("\(status.percent)%").font(.system(.title2, design: .rounded).monospacedDigit().weight(.semibold))
                if status.isRunning {
                    Button("취소", action: cancel).disabled(status.isCancelling)
                }
            }
            ProgressView(value: Double(status.percent), total: 100)
                .accessibilityLabel(status.message)
                .accessibilityValue("\(status.percent)퍼센트")
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }
}
