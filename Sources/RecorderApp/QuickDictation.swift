import AppKit
import Carbon
@preconcurrency import ApplicationServices
import Combine
import RecorderCapture
import RecorderCore
import SwiftUI

@MainActor final class QuickDictation: ObservableObject {
    enum Phase { case idle, preparing, listening, finishing }
    enum Delivery { case none, copied, pasteRequested, empty, cancelled, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var pendingStart = false
    @Published private(set) var delivery: Delivery = .none
    @Published private(set) var message = "Ctrl+Space를 눌러 받아쓰기를 시작하세요."
    @Published private(set) var preview = ""
    @Published private(set) var lastResult = ""
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var shortcutReady = false
    @Published private(set) var escapeReady = false
    @Published private(set) var accessibilityGranted: Bool
    @Published private(set) var pasteBlockedByPermission = false
    @Published private(set) var microphoneSelectionRequired = false
    var openRecorderWindow: (() -> Void)?
    @Published var enabled: Bool {
        didSet { preferences.set(enabled, forKey: "dictationEnabled"); configureShortcut() }
    }
    @Published var automaticallyRequestPermission: Bool {
        didSet { preferences.set(automaticallyRequestPermission, forKey: "dictationAutomaticallyRequestPermission") }
    }
    private let preferences: UserDefaults
    private let isAccessibilityTrusted: () -> Bool
    private let promptForAccessibility: () -> Void
    private let recorder: CaptureSessionController
    private let microphone = MicrophoneInput()
    private var speech: DictationSession?
    private var token: UUID?
    private var targetPID: pid_t?
    private var pendingIntent: UUID?
    private var refresh: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var panel: CaptionPanel?
    private var hotkey: EventHotKeyRef?
    private var escapeHotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var operation: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var ownsInput = false
    static var hotkeyAction: (() -> Void)?
    static var escapeAction: (() -> Void)?
    var active: Bool { phase != .idle || pendingStart }
    var canStart: Bool { recorder.canManageRecords && !recorder.selectedDeviceID.isEmpty }
    var statusTitle: String {
        if pendingStart { return "준비 중" }
        switch phase {
        case .preparing: return "준비 중"
        case .listening: return "듣는 중"
        case .finishing: return "변환 중"
        case .idle:
            switch delivery {
            case .copied: return pasteBlockedByPermission ? "자동 입력 권한 필요" : "복사 완료"
            case .pasteRequested: return "입력 요청 완료"
            case .empty: return "인식된 말이 없어요"
            case .cancelled: return "받아쓰기 취소됨"
            case .failed: return "확인이 필요해요"
            case .none: return "빠른 받아쓰기"
            }
        }
    }

    init(recorder: CaptureSessionController, preferences: UserDefaults = .standard,
         isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         promptForAccessibility: @escaping () -> Void = { QuickDictation.openAccessibilityPermission() }) {
        self.recorder = recorder
        self.preferences = preferences
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.promptForAccessibility = promptForAccessibility
        enabled = preferences.object(forKey: "dictationEnabled") as? Bool ?? true
        automaticallyRequestPermission = preferences.object(forKey: "dictationAutomaticallyRequestPermission") as? Bool ?? true
        accessibilityGranted = isAccessibilityTrusted()
    }

    isolated deinit {
        refresh?.invalidate(); hideTask?.cancel()
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let escapeHotkey { UnregisterEventHotKey(escapeHotkey) }
        if let handler { RemoveEventHandler(handler) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
    }

    func install() {
        guard handler == nil else { return }
        Self.hotkeyAction = { [weak self] in self?.toggle() }
        Self.escapeAction = { [weak self] in Task { await self?.cancel() } }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x4D524443 else { return OSStatus(eventNotHandledErr) }
            let actionID = id.id
            guard actionID == 1 || actionID == 2 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in
                if actionID == 1 { QuickDictation.hotkeyAction?() }
                else { QuickDictation.escapeAction?() }
            }
            return noErr
        }, 1, &spec, nil, &handler)
        guard status == noErr else { message = "전역 단축키를 등록하지 못했습니다. 앱을 다시 실행하세요."; return }
        configureShortcut()
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.cancel() }
        }
    }

    private func configureShortcut() {
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        shortcutReady = false
        guard enabled, handler != nil else { return }
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey), EventHotKeyID(signature: 0x4D524443, id: 1),
                                         GetApplicationEventTarget(), 0, &hotkey)
        shortcutReady = status == noErr
        if !shortcutReady { message = "Ctrl+Space가 사용 중입니다. 시스템 설정 → 키보드 → 키보드 단축키 → 입력 소스에서 겹치는 단축키를 해제하고 다시 켜세요." }
    }

    private func registerEscape() {
        guard handler != nil, escapeHotkey == nil else { return }
        escapeReady = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: 0x4D524443, id: 2),
                                          GetApplicationEventTarget(), 0, &escapeHotkey) == noErr
    }

    /// A menu can activate this app. In that case keep clipboard-only delivery;
    /// never revive a previously active app or guess an input destination.
    static func pasteTarget(frontmostPID: pid_t?, ownPID: pid_t) -> pid_t? {
        guard let frontmostPID, frontmostPID != ownPID else { return nil }
        return frontmostPID
    }

    func toggle() {
        if pendingStart { Task { await cancel() }; return }
        switch phase {
        case .idle:
            let target = Self.pasteTarget(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                ownPID: ProcessInfo.processInfo.processIdentifier)
            operation = Task { await start(target: target) }
        case .listening: phase = .finishing; operation = Task { await finish() }
        case .preparing: operation?.cancel(); Task { await cancel() }
        case .finishing: break
        }
    }

    func toggleFromMenu() {
        guard !pendingStart else { return }
        let candidate = Self.pasteTarget(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier)
        if phase == .idle {
            let intent = UUID()
            pendingIntent = intent; pendingStart = true
            operation = Task {
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return }
                guard !Task.isCancelled else { return }
                let target = candidate ?? Self.pasteTarget(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    ownPID: ProcessInfo.processInfo.processIdentifier)
                await start(target: target, intent: intent)
            }
        } else if phase == .listening {
            phase = .finishing
            operation = Task {
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return }
                guard !Task.isCancelled else { return }
                await finish()
            }
        }
    }

    private func start(target: pid_t?, intent: UUID? = nil) async {
        guard !Task.isCancelled, phase == .idle else { return }
        if let intent {
            guard pendingStart, pendingIntent == intent else { return }
        } else if pendingStart { return }
        pendingStart = false; pendingIntent = nil
        microphoneSelectionRequired = false
        if recorder.canManageRecords && !recorder.devices.contains(where: { $0.id == recorder.selectedDeviceID }) {
            delivery = .failed
            microphoneSelectionRequired = true
            pasteBlockedByPermission = false
            message = "마이크를 먼저 선택해 주세요. 녹음 창의 말풍선이나 설정 → 일반에서 선택할 수 있어요."
            showPanel(); return
        }
        if recorder.canManageRecords && !prepareAutomaticInputPermission() {
            showPanel(); return
        }
        guard recorder.acquireDictationInput() else {
            delivery = .failed; message = "녹음·파일 전사가 끝난 뒤 받아쓰기를 시작하세요."
            showPanel(); return
        }
        ownsInput = true
        let run = UUID(); token = run
        targetPID = target
        pasteBlockedByPermission = false; refreshAccessibility()
        phase = .preparing; delivery = .none; preview = ""; duration = 0; inputLevel = 0
        message = "마이크와 \(recorder.transcriptionDisplayName)를 준비하고 있어요."
        registerEscape(); showPanel()
        guard await MicrophoneInput.requestPermission(), !Task.isCancelled, token == run else {
            if token == run { await cancel(message: "받아쓰기 취소 또는 마이크 권한 확인 필요", failed: !Task.isCancelled) }; return
        }
        do {
            guard let device = recorder.devices.first(where: { $0.id == recorder.selectedDeviceID }) else {
                throw DictationFailure.message("설정 → 일반에서 입력 장치를 선택하세요.")
            }
            let rate = try microphone.prepare(device: device)
            let engine = try DictationSession(engine: recorder.transcriptionEngine, model: recorder.whisperModel, sampleRate: rate)
            let meter = CaptureMeter()
            speech = engine
            try await engine.start(onFailure: { [weak self] message in
                Task { @MainActor in
                    if self?.token == run { await self?.cancel(message: message, failed: true) }
                }
            }, onRetry: { [weak self] in
                Task { @MainActor in
                    guard let self, self.token == run, self.phase == .preparing else { return }
                    self.message = "Apple 음성 인식 연결을 다시 준비하고 있어요. · 1회 재시도"
                }
            })
            guard !Task.isCancelled, token == run else { engine.cancel(); return }
            try microphone.start(device: device, onFrame: { [weak self] frame in
                meter.accept(frame.samples)
                if !engine.offer(frame) {
                    Task { @MainActor in if self?.token == run { await self?.cancel(message: "입력이 중단됐거나 5분 제한을 넘었습니다.", failed: true) } }
                }
            }, onFailure: { [weak self] _ in
                Task { @MainActor in if self?.token == run { await self?.cancel(message: "마이크 입력이 중단됐습니다.", failed: true) } }
            })
            phase = .listening; message = "Ctrl+Space를 다시 누르면 완료합니다."
            refresh = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.token == run else { return }
                    self.duration = engine.duration
                    self.inputLevel = meter.read().level
                }
            }
        } catch {
            if token == run {
                let explanation = (error as? DictationFailure)?.errorDescription
                    ?? (error as? AppleSpeechFailure)?.errorDescription
                    ?? (error as? DictationSessionError)?.errorDescription
                    ?? (error as? WhisperDictationError)?.errorDescription
                    ?? "선택한 전사 엔진의 모델 준비와 마이크 설정을 확인하세요."
                await cancel(message: explanation, failed: true)
            }
        }
    }

    private func finish() async {
        guard let run = token, let speech else { return }
        microphone.stop(); refresh?.invalidate(); refresh = nil; inputLevel = 0
        message = "\(speech.engineName)로 한국어 전사를 마무리하고 있어요."
        do {
            let text = try await speech.finish()
            guard token == run, !Task.isCancelled else { return }
            preview = text
            if text.isEmpty { delivery = .empty; message = "조금 더 가까이에서 다시 말씀해 주세요." }
            else {
                lastResult = text
                if Self.copy(text, to: .general) {
                    delivery = .copied; message = "클립보드에 복사했습니다."
                    let copiedChangeCount = NSPasteboard.general.changeCount
                    // Allow menu dismissal/key-up before the bounded modifier-release wait.
                    try await Task.sleep(for: .milliseconds(150))
                    guard token == run, !Task.isCancelled else { return }
                    let outcome = try await DictationPasteDelivery.deliver(targetPID: targetPID,
                        ownPID: ProcessInfo.processInfo.processIdentifier, expectedChangeCount: copiedChangeCount,
                        environment: .init(trusted: { AXIsProcessTrusted() },
                            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                            modifiers: { CGEventSource.flagsState(.combinedSessionState) },
                            clipboardChangeCount: { NSPasteboard.general.changeCount },
                            isCurrent: { self.token == run },
                            postPaste: { Self.postPaste(to: $0) },
                            wait: { try await Task.sleep(for: .milliseconds(50)) }))
                    guard token == run, !Task.isCancelled else { return }
                    refreshAccessibility()
                    pasteBlockedByPermission = outcome == .needsAccessibility
                    if outcome == .requested { delivery = .pasteRequested }
                    message = outcome.message
                } else { delivery = .failed; message = "복사하지 못했습니다. 설정에서 마지막 결과를 다시 복사하세요." }
            }
            complete()
        } catch { if token == run { await cancel(message: "받아쓰기를 마무리하지 못했습니다. 다시 시도하세요.", failed: true) } }
    }

    /// Deliver only to the captured app. Posting is not proof that its input field accepted text.
    private static func postPaste(to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.postToPid(pid); up.postToPid(pid)
        return true
    }

    @discardableResult static func copy(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    @discardableResult func copyLastResult(to pasteboard: NSPasteboard = .general) -> Bool {
        guard !active, Self.copy(lastResult, to: pasteboard) else { return false }
        pasteBlockedByPermission = false
        microphoneSelectionRequired = false
        delivery = .copied; message = "마지막 결과를 클립보드에 복사했습니다."
        return true
    }

    func cancel(message: String = "받아쓰기를 취소했습니다.", failed: Bool = false) async {
        guard active else { return }
        token = nil; operation?.cancel(); pendingStart = false; pendingIntent = nil; microphone.stop()
        refresh?.invalidate(); refresh = nil
        let old = speech
        self.message = message; delivery = failed ? .failed : .cancelled
        complete(); old?.cancel()
    }
    private func complete() {
        token = nil; speech = nil; phase = .idle; pendingStart = false; pendingIntent = nil; inputLevel = 0
        if let escapeHotkey { UnregisterEventHotKey(escapeHotkey); self.escapeHotkey = nil }
        escapeReady = false
        hideTask?.cancel()
        if delivery != .failed && !pasteBlockedByPermission {
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, !self.active else { return }
                self.panel?.orderOut(nil)
            }
        }
        if ownsInput { ownsInput = false; recorder.releaseDictationInput() }
    }
    func dismissPanel() { guard !active else { return }; hideTask?.cancel(); panel?.orderOut(nil) }
    func refreshAccessibility() { accessibilityGranted = isAccessibilityTrusted() }
    /// A permission window can change focus. Never continue with the previously captured input target.
    func prepareAutomaticInputPermission() -> Bool {
        refreshAccessibility()
        guard automaticallyRequestPermission, !accessibilityGranted else { return true }
        targetPID = nil
        hideTask?.cancel()
        delivery = .failed
        pasteBlockedByPermission = true
        message = "손쉬운 사용에서 이 앱을 켠 뒤, 원래 입력칸에서 Ctrl+Space를 다시 눌러주세요."
        requestAccessibility()
        return false
    }
    func requestAccessibility() {
        refreshAccessibility()
        guard !accessibilityGranted else { return }
        promptForAccessibility()
        refreshAccessibility()
    }
    private static func openAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    #if RECORDER_UI_TESTING
    /// Presentation only: no microphone, hotkeys, clipboard, preferences, store or panel is opened.
    internal func showInterfacePreview(_ phase: Phase, delivery: Delivery = .copied, accessibilityRequired: Bool = false) {
        self.phase = phase; self.delivery = phase == .idle ? delivery : .none
        pasteBlockedByPermission = phase == .idle && accessibilityRequired
        pendingStart = false; pendingIntent = nil
        shortcutReady = true; escapeReady = phase != .idle
        duration = 12; inputLevel = 0.18
        lastResult = "오늘 회의에서 정한 내용을 확인하고 다음 주에 다시 만나겠습니다."
        preview = phase == .idle ? lastResult : ""
        switch phase {
        case .idle:
            message = pasteBlockedByPermission ? "복사 완료 · 손쉬운 사용 권한을 켜면 자동 입력됩니다."
                : delivery == .failed ? "자동 입력하지 못했습니다. 마지막 결과를 다시 복사할 수 있습니다." : "클립보드에 복사했습니다. ⌘V로 붙여넣으세요."
        case .preparing: message = "마이크와 \(recorder.transcriptionDisplayName)를 준비하고 있어요."
        case .listening: message = "Ctrl+Space를 다시 누르면 완료합니다."
        case .finishing: message = "\(recorder.transcriptionDisplayName)로 한국어 전사를 마무리하고 있어요."
        }
    }
    #endif

    /// Built without activation: keyboard input remains in the captured app.
    internal func makeOverlayPanel() -> CaptionPanel {
        let window = CaptionPanel(contentRect: NSRect(origin: .zero, size: DictationOverlayLayout.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .floating; window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = DictationOverlayHostingView(rootView: DictationOverlayView(dictation: self))
        return window
    }

    private func showPanel() {
        hideTask?.cancel()
        if panel == nil { panel = makeOverlayPanel() }
        if let frame = (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            panel?.setFrameOrigin(NSPoint(x: frame.midX - DictationOverlayLayout.size.width / 2, y: frame.minY + 24))
        }
        panel?.orderFrontRegardless()
    }
}
private enum DictationFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum DictationOverlayLayout {
    static let size = NSSize(width: 176, height: 48)
}

/// Accept a click without asking the nonactivating panel to become a key window.
@MainActor final class DictationOverlayHostingView: NSHostingView<DictationOverlayView> {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DictationOverlayView: View {
    @ObservedObject var dictation: QuickDictation
    var body: some View {
        HStack(spacing: 10) {
            DictationCatMark().frame(width: 32, height: 32)
            status.frame(maxWidth: .infinity)
            Button {
                if dictation.active { Task { await dictation.cancel() } }
                else { dictation.dismissPanel() }
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false).foregroundStyle(.white.opacity(0.6))
            .help(dictation.active ? "받아쓰기 취소 · Esc" : "닫기")
            .accessibilityLabel(dictation.active ? "받아쓰기 취소" : "닫기")
        }
        .padding(.horizontal, 12)
        .frame(width: DictationOverlayLayout.size.width, height: DictationOverlayLayout.size.height)
        .foregroundStyle(.white)
        .background(Color(red: 0.12, green: 0.19, blue: 0.16), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.1)) }
        .help("\(dictation.statusTitle) · \(dictation.message)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(dictation.statusTitle)
        .accessibilityIdentifier("dictation-pill")
    }

    @ViewBuilder private var status: some View {
        if dictation.pendingStart || dictation.phase == .preparing || dictation.phase == .finishing {
            ProgressView().controlSize(.small).tint(.white)
                .accessibilityLabel(dictation.statusTitle)
        } else if dictation.phase == .listening {
            DictationLevelBars(level: dictation.inputLevel)
                .help("Ctrl+Space로 완료 · Esc로 취소")
        } else if dictation.microphoneSelectionRequired {
            Button("마이크 선택") {
                dictation.openRecorderWindow?()
                dictation.dismissPanel()
            }
            .font(.system(size: 11, weight: .medium))
            .buttonStyle(.plain).focusable(false).foregroundStyle(.orange)
        } else if dictation.pasteBlockedByPermission {
            Button { dictation.requestAccessibility() } label: {
                Label("권한", systemImage: "exclamationmark.circle")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain).focusable(false).foregroundStyle(.orange)
            .help("자동 입력을 위해 손쉬운 사용 설정 열기")
            .accessibilityLabel("자동 입력 권한 켜기: 손쉬운 사용 설정 열기")
        } else {
            Image(systemName: resultSymbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(dictation.delivery == .failed ? .orange : .white.opacity(0.85))
                .accessibilityLabel("\(dictation.statusTitle) · \(dictation.message)")
        }
    }

    private var resultSymbol: String {
        switch dictation.delivery {
        case .pasteRequested: "checkmark"
        case .copied: "doc.on.clipboard"
        case .empty: "waveform.slash"
        case .cancelled: "minus"
        case .failed: "exclamationmark.circle"
        case .none: "ellipsis"
        }
    }
}
private struct DictationLevelBars: View {
    let level: Float
    private let weights: [CGFloat] = [0.4, 0.65, 0.85, 1, 0.72, 0.9, 0.55, 0.35]
    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(weights.indices, id: \.self) { index in
                Capsule().fill(.white.opacity(0.75))
                    .frame(width: 3, height: 3 + CGFloat(InputLevelScale.fraction(level)) * 18 * weights[index])
            }
        }.frame(width: 45, height: 22)
            .accessibilityLabel("마이크 입력 수준")
            .accessibilityValue(level > 0.005 ? "음성 수신 중" : "조용함")
    }
}

struct DictationSettingsView: View {
    @ObservedObject var dictation: QuickDictation
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("빠른 받아쓰기").font(.title3.weight(.semibold))
                Text("다른 앱에서 말한 내용을 입력합니다.").foregroundStyle(.secondary)
            }
            HStack {
                Toggle("전역 단축키 사용", isOn: $dictation.enabled).disabled(dictation.active)
                Spacer()
                Text("⌃ Space").font(.system(.body, design: .monospaced).weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 7).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            }
            Text("한 번 눌러 시작하고, 다시 눌러 완료합니다. 결과는 클립보드에 남고 현재 입력칸에 붙여넣기를 시도합니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Label("완료 후 클립보드에 자동 복사", systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(RecorderStyle.accent)
                Spacer()
                Button("자동 입력 권한…") { dictation.requestAccessibility() }
            }
            Label(dictation.accessibilityGranted ? "커서 위치 자동 입력 사용 가능" : "자동 입력에 손쉬운 사용 권한이 필요합니다.",
                  systemImage: dictation.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle")
                .font(.callout).foregroundStyle(dictation.accessibilityGranted ? RecorderStyle.accent : .orange)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("권한이 없으면 자동으로 요청", isOn: $dictation.automaticallyRequestPermission)
                    .disabled(dictation.active)
                Text("받아쓰기 시작 시 손쉬운 사용 설정을 엽니다. 끄면 권한 없이 클립보드 복사만 사용할 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if dictation.enabled && !dictation.shortcutReady {
                Label("Ctrl+Space를 등록하지 못했습니다. 입력 소스 단축키와 겹치는지 확인하세요.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            DisclosureGroup("단축키와 권한 안내") {
                Text("Ctrl+Space로 입력 언어가 바뀐다면 시스템 설정 → 키보드 → 키보드 단축키 → 입력 소스에서 해당 조합을 해제하세요. 자동 입력에는 손쉬운 사용 권한이 필요합니다. 한 번에 최대 5분이며, 받아쓰기 음원은 기록 목록에 저장하지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
            }.font(.callout)
            Divider()
            Text(dictation.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if !dictation.lastResult.isEmpty {
                HStack {
                    Text("마지막 결과").font(.headline)
                    Spacer()
                    Button("다시 복사", systemImage: "doc.on.doc") { dictation.copyLastResult() }.disabled(dictation.active)
                }
                ScrollView {
                    Text(dictation.lastResult).font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 130)
            }
        }
        .onAppear { dictation.refreshAccessibility() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            dictation.refreshAccessibility()
        }
    }
}

struct DictationMenuView: View {
    @ObservedObject var dictation: QuickDictation
    @ObservedObject var model: CaptureSessionController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        if model.captureState == .recording {
            Text("녹음 중 · \(CaptureSessionController.time(model.displayedElapsedMS))")
        } else if model.finalizingCapture { Text(model.phase) }
        else if model.captureState == .paused { Text("녹음 일시정지 · \(CaptureSessionController.time(model.displayedElapsedMS))") }
        if dictation.active {
            Text(dictation.statusTitle)
            if dictation.phase == .listening {
                Button("받아쓰기 완료   ⌃Space") { dictation.toggleFromMenu() }
            }
            Button("받아쓰기 취소") { Task { await dictation.cancel() } }
        } else {
            Button("받아쓰기 시작   ⌃Space") { dictation.toggleFromMenu() }
                .disabled(!dictation.canStart)
        }
        if model.ready && !model.isActive && model.selectedDeviceID.isEmpty {
            Button("마이크 선택…") {
                RecorderSettingsNavigation.shared.tab = .general
                openSettings(); NSApp.activate(ignoringOtherApps: true)
            }
        }
        Button("마지막 결과 복사") { dictation.copyLastResult() }
            .disabled(dictation.lastResult.isEmpty || dictation.active)
        if !dictation.active && !dictation.canStart {
            Text(model.captureState == .recording || model.captureState == .paused
                 ? "녹음을 종료하면 받아쓸 수 있습니다." : "입력 장치와 작업 상태를 확인하세요.")
        }
        Divider()
        if model.captureState == .recording {
            Button("녹음 일시정지") { Task { await model.pause() } }.disabled(model.busy)
        } else if model.captureState == .paused {
            Button("이어서 녹음") { Task { await model.resume() } }.disabled(!model.canResume)
        }
        if model.captureState == .recording || model.captureState == .paused {
            Button("녹음 종료") { Task { await model.finish() } }.disabled(model.busy)
            Divider()
        }
        Button("녹음 창 열기") { openWindow(id: "recorder"); NSApp.activate(ignoringOtherApps: true) }
        Button("설정…") { openSettings(); NSApp.activate(ignoringOtherApps: true) }
            .keyboardShortcut(",", modifiers: .command)
        Divider()
        Button("종료") { NSApp.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
    }
}
