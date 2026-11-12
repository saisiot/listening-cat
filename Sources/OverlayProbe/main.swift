import AppKit
import SwiftUI

@main
struct OverlayProbeApp: App {
    @NSApplicationDelegateAdaptor(ProbeAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class ProbeAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let model = ProbeModel()
    private var panel: OverlayPanel?
    private var controlWindow: NSWindow?
    private var screenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        createPanel()
        showControls()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restorePanelPosition() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    func createPanel() {
        let panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 116),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.contentView = NSHostingView(rootView: OverlayView(model: model))
        self.panel = panel
        restorePanelPosition()
        if model.isVisible { panel.orderFrontRegardless() }
    }

    func restorePanelPosition() {
        guard let panel else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let savedName = UserDefaults.standard.string(forKey: "overlay.screenName")
        let screen = screens.first(where: { $0.localizedName == savedName }) ?? NSScreen.main ?? screens[0]
        if screen.localizedName != savedName {
            UserDefaults.standard.set(screen.localizedName, forKey: "overlay.screenName")
        }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let bottomInset = CGFloat(UserDefaults.standard.double(forKey: "overlay.bottomInset"))
        let x = visible.midX - size.width / 2
        let y = visible.minY + max(18, bottomInset)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func setVisible(_ visible: Bool) {
        model.isVisible = visible
        if visible {
            if panel == nil { createPanel() }
            restorePanelPosition()
            panel?.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
    }

    func showControls() {
        if let controlWindow {
            controlWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 390),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Overlay Probe 제어"
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ControlView(model: model, delegate: self))
        controlWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func startSyntheticDisplay() {
        model.message = "합성 표시 시험 · 실제 전사 아님"
        setVisible(true)
        Task { @MainActor [weak model] in
            // Simulates a changing subtitle without accessing a microphone or a service.
            try? await Task.sleep(for: .seconds(2))
            guard let model, model.isVisible else { return }
            model.message = "합성 표시 시험 · 실제 전사 아님\n자막 갱신 중에도 다른 앱의 입력 초점이 유지되는지 확인하세요."
        }
    }
}

@MainActor
final class ProbeModel: ObservableObject {
    @Published var message = "테스트를 시작하면 고정 합성 문장이 표시됩니다."
    @Published var isVisible = true
    @Published var textSize: Double = UserDefaults.standard.object(forKey: "overlay.textSize") as? Double ?? 24
    @Published var opacity: Double = UserDefaults.standard.object(forKey: "overlay.opacity") as? Double ?? 0.82
    @Published var selectedScreen = UserDefaults.standard.string(forKey: "overlay.screenName") ?? NSScreen.main?.localizedName ?? ""

    var screenNames: [String] { NSScreen.screens.map(\.localizedName) }

    func saveSettings() {
        UserDefaults.standard.set(textSize, forKey: "overlay.textSize")
        UserDefaults.standard.set(opacity, forKey: "overlay.opacity")
        UserDefaults.standard.set(selectedScreen, forKey: "overlay.screenName")
    }
}

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct OverlayView: View {
    @ObservedObject var model: ProbeModel

    var body: some View {
        Text(model.message)
            .font(.system(size: model.textSize, weight: .medium, design: .rounded))
            .multilineTextAlignment(.center)
            .lineLimit(4)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .background(Color.gray.opacity(model.opacity), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.13), lineWidth: 1))
            .padding(4)
    }
}

private struct ControlView: View {
    @ObservedObject var model: ProbeModel
    weak var delegate: ProbeAppDelegate?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("0단계 오버레이 초점 실험").font(.title2.bold())
            Text("마이크·실제 전사·네트워크를 사용하지 않습니다.")
                .font(.callout).foregroundStyle(.secondary)
            Button("합성 표시 시험 시작") { delegate?.startSyntheticDisplay() }
                .controlSize(.large)
            Toggle("오버레이 표시", isOn: Binding(
                get: { model.isVisible },
                set: { delegate?.setVisible($0) }
            ))
            VStack(alignment: .leading) {
                Text("글자 크기: \(Int(model.textSize)) pt")
                Slider(value: $model.textSize, in: 16...40, step: 1).onChange(of: model.textSize) { _, _ in model.saveSettings() }
            }
            VStack(alignment: .leading) {
                Text("배경 불투명도: \(Int(model.opacity * 100))%")
                Slider(value: $model.opacity, in: 0.35...0.96, step: 0.01).onChange(of: model.opacity) { _, _ in model.saveSettings() }
            }
            Picker("표시 모니터", selection: $model.selectedScreen) {
                ForEach(model.screenNames, id: \.self) { Text($0).tag($0) }
            }.onChange(of: model.selectedScreen) { _, _ in
                model.saveSettings()
                delegate?.restorePanelPosition()
            }
            Text("초점 검증은 다른 앱에서 직접 타이핑해야 합니다.")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(minWidth: 430, minHeight: 390)
    }
}
