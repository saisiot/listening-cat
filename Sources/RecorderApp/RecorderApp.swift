import AppKit
import SwiftUI
import RecorderCapture
import RecorderCore

@MainActor private enum Runtime {
    static let model: CaptureSessionController = {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--test-root"), args.indices.contains(index + 1) {
            return CaptureSessionController(root: URL(fileURLWithPath: args[index + 1],isDirectory: true))
        }
        return CaptureSessionController()
    }()
    static let overlay = TranscriptOverlay(model: model)
    static let dictation = QuickDictation(recorder: model)
    static let permissions = LaunchPermissions()
}

@main struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(RecorderDelegate.self) private var delegate
    var body: some Scene {
        Window("낮말은고양이가듣고", id: "recorder") {
            RecorderView(model: Runtime.model, setOverlayVisible: { Runtime.overlay.setVisible($0) }, dictation: Runtime.dictation, permissions: Runtime.permissions)
                .task {
                    await Runtime.model.initialize(); Runtime.dictation.install()
                    if !CommandLine.arguments.contains("--test-root") {
                        await Runtime.permissions.prepare(model: Runtime.model, dictation: Runtime.dictation)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    guard !CommandLine.arguments.contains("--test-root") else { return }
                    Task { await Runtime.permissions.prepare(model: Runtime.model, dictation: Runtime.dictation) }
                }
        }
        .defaultSize(width: 1100, height: 780)
        Settings {
            RecorderSettingsView(model: Runtime.model, dictation: Runtime.dictation,
                                 setOverlayVisible: { Runtime.overlay.setVisible($0) })
                .tint(RecorderStyle.accent)
        }
        MenuBarExtra {
            DictationMenuView(dictation: Runtime.dictation, model: Runtime.model)
        } label: {
            RecordingMenuBarLabel(model: Runtime.model, dictation: Runtime.dictation)
        }
    }
}

@MainActor final class RecorderDelegate: NSObject, NSApplicationDelegate {
    private var finishing = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finishing { return .terminateNow }
        if Runtime.model.busy && !Runtime.model.preparing && !Runtime.model.preparingTranscriptionModel && !Runtime.dictation.active { NSSound.beep(); return .terminateCancel }
        finishing = true
        Task { await Runtime.dictation.cancel(); await Runtime.model.shutdown(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// HSplitView's legacy builder erases actor isolation. Materialize its content on
// MainActor, then give the synchronous container a callback that only returns a value.
// This removes the dynamic executor check at the observed macOS 26.6.2 crash boundary,
// while retaining compile-time isolation and all other runtime checks.
nonisolated private func assembledSplit<Content: View>(_ content: Content) -> HSplitView<Content> {
    HSplitView { content }
}

@MainActor private func recorderSplit<Content: View>(
    @ViewBuilder content: @MainActor () -> Content
) -> HSplitView<Content> {
    assembledSplit(content())
}

@MainActor struct RecorderView: View {
    @Environment(\.openWindow) private var openWindow
    // Subscribe in each region, keeping the split callback outside actor checking.
    let model: CaptureSessionController
    var setOverlayVisible: @MainActor (Bool) -> Void
    var dictation: QuickDictation? = nil
    var permissions: LaunchPermissions? = nil
    @State private var newRecordingRequest = UUID()
    var body: some View {
        recorderSplit {
            RecordingsSidebar(model: model, onNewRecording: { newRecordingRequest = UUID() })
            RecordingWorkspace(model: model, setOverlayVisible: setOverlayVisible,
                               newRecordingRequest: newRecordingRequest, dictation: dictation, permissions: permissions)
        }
        .onAppear {
            // The floating AppKit panel has no SwiftUI scene environment of its own.
            dictation?.openRecorderWindow = {
                openWindow(id: "recorder")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .frame(minWidth: 860, minHeight: 640)
        .background(RecorderStyle.background)
        .tint(RecorderStyle.accent)
    }
}

/// The toolbar and transport stay outside the transcript's scroll view.
@MainActor private struct RecordingWorkspace: View {
    @ObservedObject var model: CaptureSessionController
    @Environment(\.openSettings) private var openSettings
    @State private var renameRequest: RecordRenameRequest?
    @FocusState private var titleFocused: Bool
    var setOverlayVisible: @MainActor (Bool) -> Void
    let newRecordingRequest: UUID
    var dictation: QuickDictation?
    var permissions: LaunchPermissions?

    var body: some View {
        VStack(spacing: 0) {
            header
            notices
            if model.captureState == nil && model.segments.isEmpty {
                newRecordingSetup
            } else {
                RecordingReviewView(model: model, playback: model.playback)
                    .padding(.horizontal, 28).padding(.top, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let status = model.importStatus {
                AudioImportProgressView(status: status, cancel: { model.cancelAudioImport() })
            }
            RecordingTransport(model: model)
        }
        .frame(minWidth: 600, maxWidth: .infinity, maxHeight: .infinity)
        .background(RecorderStyle.background)
        .sheet(item: $renameRequest) { request in
            RenameRecordSheet(model: model, session: request.session)
        }
        .onChange(of: newRecordingRequest) { _, _ in titleFocused = model.captureState == nil }
        .onChange(of: model.overlayVisible) { _, visible in setOverlayVisible(visible) }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 7) {
                if model.captureState == nil {
                    TextField("기록 이름", text: $model.title)
                        .textFieldStyle(.plain).font(.system(size: 25, weight: .semibold))
                        .focused($titleFocused).disabled(model.isActive)
                        .accessibilityIdentifier("recording-title")
                } else {
                    Text(model.title).font(.system(size: 25, weight: .semibold))
                        .lineLimit(2).textSelection(.enabled)
                }
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Button {
                    model.overlayVisible.toggle()
                } label: {
                    Label(model.overlayVisible ? "자막 숨기기" : "자막 표시",
                          systemImage: model.overlayVisible ? "captions.bubble.fill" : "captions.bubble")
                }
                .buttonStyle(.borderless).fixedSize()
                .help("화면 아래 자막 창을 표시하거나 숨깁니다.")
                .accessibilityIdentifier("toggle-captions")
                .accessibilityValue(model.overlayVisible ? "표시됨" : "숨김")
                TranscriptExportButton(model: model).buttonStyle(.borderless)
                Menu {
                    Button("오디오 가져오기…", systemImage: "square.and.arrow.down") { chooseAudioFile(for: model) }
                        .keyboardShortcut("o").disabled(!model.canImportAudio)
                    if let snapshot = model.selectedSnapshot {
                        Button("이름 변경…", systemImage: "pencil") { renameRequest = RecordRenameRequest(session: snapshot.session) }
                            .disabled(!model.canManageRecords)
                    }
                    Button("기록 파일 보기", systemImage: "folder") { Task { await model.exportCurrent() } }
                        .disabled(model.busy || model.captureState == nil)
                    Divider()
                    Button("설정…", systemImage: "gearshape") { openSettings() }
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .fixedSize().help("기록 작업 및 설정").accessibilityLabel("기록 메뉴")
            }.padding(.top, 5)
        }
        .padding(.horizontal, 28).padding(.top, 27).padding(.bottom, 20)
    }

    private var subtitle: String {
        if model.captureState == .recording || model.captureState == nil {
            let device = model.devices.first { $0.id == model.selectedDeviceID }?.name ?? "입력 장치 선택 필요"
            return "\(model.recordingMode == .onlineMeeting ? "온라인 회의" : "대면") · \(device)"
        }
        if let value = model.selectedSnapshot {
            return value.session.startedAt.formatted(date: .abbreviated, time: .shortened)
        }
        return model.captureState == .paused ? "일시정지된 녹음" : "저장된 기록"
    }

    @ViewBuilder private var notices: some View {
        if model.ready && !model.isActive, let permissions, let dictation {
            LaunchPermissionNotice(permissions: permissions, dictation: dictation)
        }
        MicrophoneSelectionHint(model: model)
        if let error = model.errorMessage {
            WorkspaceNotice(message: error, symbol: "exclamationmark.triangle", warning: true)
        }
        if !model.recoveryText.isEmpty {
            WorkspaceNotice(message: model.recoveryText, symbol: "arrow.clockwise.circle", warning: true)
        }
        if let message = model.managementMessage {
            WorkspaceNotice(message: message, symbol: "checkmark.circle", warning: false)
        }
    }

    private var newRecordingSetup: some View {
        VStack(alignment: .leading, spacing: 22) {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("녹음을 준비하세요").font(.title3.weight(.semibold))
                Text("음원과 한국어 전사록을 이 Mac에 저장합니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 16) {
                Picker("녹음 방식", selection: $model.recordingMode) {
                    ForEach(RecordingMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                Picker("마이크", selection: Binding(get: { model.selectedDeviceID }, set: { model.selectInputDevice($0) })) {
                    Text(model.devices.isEmpty ? "사용 가능한 마이크 없음" : "입력 장치 선택").tag("")
                    ForEach(model.devices) { device in Text(device.name).tag(device.id) }
                }
                if model.recordingMode == .onlineMeeting {
                    Text("마이크와 Mac 소리를 함께 녹음합니다. 알림·음악도 포함되므로 이어폰 사용을 권장합니다.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(model.isActive)
            HStack(spacing: 14) {
                Button(model.previewing ? "마이크 확인 종료" : "마이크 확인") {
                    if model.previewing { model.stopPreview() }
                    else { Task { await model.previewInput() } }
                }.disabled(model.busy || model.preparing || model.selectedDeviceID.isEmpty)
                CompactInputMeter(amplitude: model.level, clipped: model.clipped,
                                  active: model.previewing, label: "마이크")
                Spacer()
                Button("세부 설정", systemImage: "slider.horizontal.3") { openSettings() }
                    .buttonStyle(.borderless)
            }
            if model.transcriptionEngine == .whisper && !model.whisperModelInstalled {
                Label("전사하려면 Whisper 모델을 준비해 주세요.", systemImage: "arrow.down.circle")
                    .font(.callout).foregroundStyle(.secondary)
                Button("모델 설정 열기") { RecorderSettingsNavigation.shared.tab = .models; openSettings() }
            }
            Spacer(minLength: 16)
            Button("기존 오디오 가져오기…", systemImage: "square.and.arrow.down") { chooseAudioFile(for: model) }
                .buttonStyle(.borderless).disabled(!model.canImportAudio)
            Text("설정에서 업체·프로젝트를 분류하거나 Ctrl+Space 받아쓰기를 준비할 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 28).padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct WorkspaceNotice: View {
    let message: String
    let symbol: String
    let warning: Bool
    var body: some View {
        Label(message, systemImage: symbol).font(.callout)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .textSelection(.enabled).lineLimit(3).help(message)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28).padding(.bottom, 12)
    }
}

@MainActor private struct RecordingTransport: View {
    @ObservedObject var model: CaptureSessionController
    @Environment(\.openSettings) private var openSettings
    @State private var showingDetails = false
    private var status: String {
        if model.preparing { return "준비 중" }
        if model.previewing { return "마이크 확인" }
        if model.finalizingCapture { return model.captureState == .paused ? "일시정지" : "입력 중단" }
        switch model.captureState {
        case .recording: return "녹음 중"
        case .paused: return "일시정지"
        case .ended: return "녹음 종료"
        case .interrupted: return "중단됨"
        case nil: return model.previewing ? "마이크 확인" : "준비"
        }
    }
    private var color: Color {
        if model.previewing { return RecorderStyle.accent }
        switch model.captureState { case .recording: return .red; case .paused, .interrupted: return .orange; default: return .secondary }
    }
    private var capturingOnline: Bool { model.recordingMode == .onlineMeeting && !model.previewing }
    var body: some View {
        VStack(spacing: 12) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { clock; Spacer(minLength: 10); actions }
                VStack(alignment: .leading, spacing: 12) { clock; actions }
            }
            .padding(.horizontal, 28)
            if model.captureState == .recording || model.previewing {
                HStack(spacing: 20) {
                    CompactInputMeter(amplitude: capturingOnline ? model.microphoneLevel : model.level,
                                      clipped: capturingOnline ? model.microphoneClipped : model.clipped,
                                      active: !model.finalizingCapture, label: "마이크")
                    if capturingOnline {
                        CompactInputMeter(amplitude: model.systemLevel, clipped: model.systemClipped,
                                          active: !model.finalizingCapture, label: "Mac 소리")
                    }
                    Spacer(minLength: 0)
                }.padding(.horizontal, 28)
            }
            if model.busy && (model.preparing || model.finalizingCapture) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(model.phase).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.preparing { Button("준비 취소") { model.cancelPreparation() }.font(.caption) }
                }.padding(.horizontal, 28)
            }
            HStack(spacing: 12) {
                Button { showingDetails.toggle() } label: {
                    Label(model.captureState == nil ? "이 Mac에 저장" : "음원 저장 확인 \(CaptureSessionController.time(model.durableMS))",
                          systemImage: "checkmark")
                        .lineLimit(1)
                }.buttonStyle(.plain).help("저장 및 전사 상태 자세히 보기")
                Spacer(minLength: 0)
                Button {
                    RecorderSettingsNavigation.shared.tab = .models
                    openSettings()
                } label: {
                    HStack(spacing: 4) {
                        Text(model.transcriptionDisplayName).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                    }
                }.buttonStyle(.plain).help("전사 모델 설정")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 28)
            if model.captureState == .recording || model.finalizingCapture {
                Text(model.speechText).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28)
            }
        }
        .padding(.bottom, 18)
        .background(RecorderStyle.background)
        .accessibilityIdentifier("recording-transport")
        .popover(isPresented: $showingDetails, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("기록 상태").font(.headline)
                Label(model.phase, systemImage: "waveform")
                Label(model.storageText, systemImage: "internaldrive")
                Label(model.speechText, systemImage: "text.bubble")
                if let error = model.errorMessage { Text(error).foregroundStyle(.orange) }
            }.font(.callout).textSelection(.enabled).padding(20).frame(width: 360, alignment: .leading)
        }
    }
    private var clock: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) { Circle().fill(color).frame(width: 7, height: 7); Text(status).font(.callout) }
            Text(CaptureSessionController.time(model.displayedElapsedMS))
                .font(.system(size: 26, weight: .medium, design: .rounded).monospacedDigit())
        }.fixedSize(horizontal: true, vertical: false)
    }
    private var actions: some View {
        HStack(spacing: 9) {
            if model.previewing {
                Button("마이크 확인 종료", systemImage: "stop.fill") { model.stopPreview() }
                    .buttonStyle(RecorderPrimaryButtonStyle())
            } else if model.captureState == nil {
                Button("녹음 시작", systemImage: "record.circle") { Task { await model.start() } }
                    .buttonStyle(RecorderPrimaryButtonStyle())
                    .disabled(!model.canStart || model.selectedDeviceID.isEmpty || model.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if model.captureState == .recording {
                Button("일시정지", systemImage: "pause.fill") { Task { await model.pause() } }
                    .buttonStyle(RecorderPrimaryButtonStyle()).disabled(model.busy)
                    .accessibilityIdentifier("pause-recording")
            } else {
                Button("이어서 녹음", systemImage: "play.fill") { Task { await model.resume() } }
                    .buttonStyle(RecorderPrimaryButtonStyle()).disabled(!model.canResume)
            }
            if model.captureState != nil && model.captureState != .ended && !model.previewing {
                Button("종료", systemImage: "stop.fill") { Task { await model.finish() } }
                    .disabled(model.busy).accessibilityLabel("녹음 종료")
            }
            Button("중요 지점", systemImage: "bookmark") { Task { await model.addBookmark() } }
                .disabled(!model.canMarkBookmark)
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .help("현재 녹음 또는 재생 위치에 표시 · ⇧⌘B")
        }.controlSize(.large).fixedSize(horizontal: true, vertical: false)
    }
}

/// Small, truthful input meter. UI ticks never animate or imply audio that was not captured.
struct CompactInputMeter: View {
    let amplitude: Float
    let clipped: Bool
    let active: Bool
    let label: String
    private var fraction: Float { active ? InputLevelScale.fraction(amplitude) : 0 }
    var body: some View {
        HStack(spacing: 7) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach(0..<12) { index in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Float(index) / 12 < fraction ? (clipped ? Color.orange : RecorderStyle.accent) : Color.secondary.opacity(0.15))
                        .frame(width: 3, height: 10)
                }
            }
            if clipped { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).font(.caption2) }
        }
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) 입력 레벨")
        .accessibilityValue(!active ? "입력 대기" : clipped ? "입력 과다" : "\(Int(fraction * 100))퍼센트")
    }
}

struct CaptionView: View {
    @ObservedObject var model: CaptureSessionController
    var body: some View {
        let segment = CaptionPageLayout.latestSegment(in: model.segments)
        CaptionPageView(text: segment?.text ?? model.speechText, isPartial: segment?.state == .partial)
            .equatable()
    }
}

/// Audio meter ticks do not remeasure unchanged caption text.
struct CaptionPageView: View, Equatable {
    let text: String
    let isPartial: Bool
    var body: some View {
        GeometryReader { geometry in
            // Reserve padding and a small safety margin so the measured line never ellipsizes.
            let lines = CaptionPageLayout.latestPage(in: text, width: max(1, geometry.size.width - 52))
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(Font(CaptionPageLayout.font)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.gray.opacity(0.84), in: RoundedRectangle(cornerRadius: 18))
            .overlay(alignment: .topTrailing) {
                if isPartial {
                    Text("인식 중").font(.system(size: 9)).foregroundStyle(.white.opacity(0.8))
                        .padding(.top, 6).padding(.trailing, 46)
                }
            }
            .padding(4)
            .accessibilityLabel(isPartial ? "인식 중인 자막" : "자막")
            .accessibilityValue(lines.joined(separator: " "))
        }
        .transaction { $0.animation = nil }
    }
}
