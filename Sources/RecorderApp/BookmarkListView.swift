import SwiftUI
import RecorderCore
import RecorderCapture

@MainActor struct BookmarkListView: View {
    @ObservedObject var model: CaptureSessionController
    @ObservedObject var playback: RecordingPlaybackController
    @State private var label = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.selectedSessionID != nil {
                HStack(spacing: 10) {
                    TextField("메모를 남겨 보세요", text: $label)
                        .textFieldStyle(.plain).padding(10)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                    Button(model.captureState == .recording ? "지금 표시" : "재생 위치 표시", systemImage: "bookmark") {
                        let note = label
                        Task {
                            await model.addBookmark(label: note)
                            if model.bookmarkMessage == "중요 지점을 저장했습니다." { label = "" }
                        }
                    }.disabled(!model.canMarkBookmark)
                }
                Text(model.captureState == .recording
                     ? "현재 녹음 시점에 메모를 연결합니다."
                     : "음원을 원하는 위치로 옮긴 뒤 표시하세요.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = model.bookmarkMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            if model.bookmarks.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Label("중요한 순간을 모아 보세요", systemImage: "bookmark")
                        .font(.system(size: 16, weight: .medium))
                    Text("녹음 중 ‘중요 지점’을 누르면 나중에 그 시점부터 다시 들을 수 있습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(.vertical, 28)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.bookmarks, id: \.id) { mark in
                            HStack(alignment: .firstTextBaseline, spacing: 18) {
                                Button {
                                    guard model.canUsePlayback else { return }
                                    playback.seekAndPlay(toMS: mark.positionMS)
                                } label: {
                                    Text(CaptureSessionController.time(model.displayedPositionMS(mark.positionMS)))
                                        .font(.system(size: 12, design: .monospaced))
                                }.buttonStyle(.plain).foregroundStyle(.tint)
                                    .disabled(!model.canUsePlayback || !playback.canPlay)
                                    .help("이 중요 지점부터 재생")
                                Text(mark.label.isEmpty ? "중요 지점" : mark.label)
                                    .font(.system(size: 15)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button(role: .destructive) {
                                    Task { await model.removeBookmark(mark.id) }
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).foregroundStyle(.secondary)
                                .help("이 표시만 제거합니다. 음원과 전사는 유지됩니다.")
                                .accessibilityLabel("중요 지점 표시 제거")
                                .disabled(!model.canMarkBookmark)
                            }.padding(.vertical, 16)
                            Divider()
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: model.selectedSessionID) { _, _ in label = "" }
    }
}
