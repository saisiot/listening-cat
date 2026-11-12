import AppKit
import SwiftUI
import RecorderCapture

final class CaptionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Receives the first click while leaving keyboard focus in the user's current app.
private final class CaptionCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor final class CaptionOverlayContentView: NSView {
    let closeButton: NSButton
    private let caption: NSView
    private let onClose: () -> Void
    private var hoverTracking: NSTrackingArea?
    private var dragOffset: NSPoint?

    init(caption: NSView, onClose: @escaping () -> Void) {
        self.caption = caption
        self.onClose = onClose
        closeButton = CaptionCloseButton(frame: .zero)
        super.init(frame: NSRect(x: 0, y: 0, width: 760, height: 140))
        addSubview(caption)
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "하단 자막 닫기")
        closeButton.imageScaling = .scaleProportionallyUpOrDown
        closeButton.isBordered = false
        closeButton.contentTintColor = .white
        closeButton.setAccessibilityLabel("하단 자막 닫기")
        closeButton.toolTip = "자막만 닫습니다. 녹음과 전사는 계속됩니다."
        closeButton.target = self
        closeButton.action = #selector(closeCaption)
        closeButton.isHidden = true
        addSubview(closeButton)
        toolTip = "자막을 드래그해서 위치를 옮길 수 있습니다."
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // The SwiftUI text is display-only. Route its clicks to the drag surface,
    // while preserving the separate close button's action and first-click behavior.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit === closeButton || hit.isDescendant(of: closeButton) { return hit }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        dragOffset = NSPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragOffset else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        window.setFrameOrigin(NSPoint(x: point.x - dragOffset.x, y: point.y - dragOffset.y))
        NSCursor.closedHand.set()
    }
    override func mouseUp(with event: NSEvent) {
        dragOffset = nil
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
        if !closeButton.isHidden { addCursorRect(closeButton.frame, cursor: .arrow) }
    }

    override func layout() {
        super.layout()
        caption.frame = bounds
        closeButton.frame = NSRect(x: max(4, bounds.width - 42), y: max(4, bounds.height - 40), width: 28, height: 28)
    }
    override func updateTrackingAreas() {
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
        hoverTracking = tracking
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }
    func setHovered(_ value: Bool) {
        closeButton.isHidden = !value
        window?.invalidateCursorRects(for: self)
    }
    @objc private func closeCaption() { onClose() }
}

@MainActor final class TranscriptOverlay {
    let panel: CaptionPanel
    private(set) var content: CaptionOverlayContentView!
    private var screenObserver: NSObjectProtocol?
    private var hasPosition = false

    init(model: CaptureSessionController) {
        panel = CaptionPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 140),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = false
        panel.isMovable = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        content = CaptionOverlayContentView(caption: NSHostingView(rootView: CaptionView(model: model))) { [weak self, weak model] in
            model?.overlayVisible = false
            self?.setVisible(false)
        }
        panel.contentView = content
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.position() }
            }
    }
    isolated deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        panel.orderOut(nil)
    }
    private func position() {
        let main = NSScreen.main
        let screens = (main.map { [$0] } ?? []) + NSScreen.screens.filter { $0 !== main }
        guard let frame = Self.fittedFrame(hasPosition ? panel.frame : nil,
                                           visibleFrames: screens.map(\.visibleFrame)) else { return }
        panel.setFrame(frame, display: true)
        hasPosition = true
    }

    /// Keep the last position for this app session, including after hiding the caption.
    /// If a display is disconnected, move the caption back inside an available screen.
    static func fittedFrame(_ current: NSRect?, visibleFrames: [NSRect]) -> NSRect? {
        guard let fallback = visibleFrames.first else { return nil }
        let screen: NSRect
        if let current, let overlap = visibleFrames.filter({ $0.intersects(current) }).max(by: {
            let a = $0.intersection(current), b = $1.intersection(current)
            return a.width * a.height < b.width * b.height
        }) { screen = overlap }
        else { screen = fallback }
        let width = max(1, min(760, screen.width - 32))
        let height = max(1, min(140, screen.height - 40))
        let desired = current?.origin ?? NSPoint(x: screen.midX - width / 2, y: screen.minY + 20)
        return NSRect(x: min(max(desired.x, screen.minX), screen.maxX - width),
                      y: min(max(desired.y, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }
    func setVisible(_ visible: Bool) {
        content.setHovered(false)
        if visible { position(); panel.orderFrontRegardless() }
        else { panel.orderOut(nil) }
    }
}
