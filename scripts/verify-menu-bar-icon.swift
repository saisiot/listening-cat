import AppKit
import SwiftUI

/// Integration probe: real MenuBarExtra -> NSStatusBarButton.image, without recorder data or audio.
@MainActor final class MenuProbeState: ObservableObject {
    static let shared = MenuProbeState()
    @Published var headphones = false
    @Published var red = false
}

@MainActor final class MenuProbeDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent(".local/menu-bar-integration")
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                var results: [[String: Any]] = []
                var idlePixels = 0
                for (name, headphones, red) in [("idle", false, false), ("recording-red", true, true),
                                                ("recording-default", true, false), ("paused", true, false), ("ended", false, false)] {
                    MenuProbeState.shared.headphones = headphones
                    MenuProbeState.shared.red = red
                    try await Task.sleep(for: .milliseconds(600))
                    let buttons = statusButtons()
                    guard buttons.count == 1, let image = buttons.first?.image else { throw ProbeFailure.message("Expected one probe-owned status button") }
                    guard image.isTemplate == !red else { throw ProbeFailure.message("Wrong template mode for \(name)") }
                    for dark in [false, true] {
                        let bitmap = try render(image, dark: dark)
                        var visible = 0, redPixels = 0, facePixels = 0
                        for y in 0..<bitmap.pixelsHigh {
                            for x in 0..<bitmap.pixelsWide {
                                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.4 else { continue }
                                visible += 1
                                let isRed = c.redComponent > c.greenComponent + 0.25 && c.redComponent > c.blueComponent + 0.25
                                if isRed { redPixels += 1 }
                                else if dark ? c.redComponent > 0.75 : c.redComponent < 0.25 { facePixels += 1 }
                            }
                        }
                        if name == "idle" { idlePixels = visible }
                        guard visible > 40, red ? redPixels > 20 && facePixels > 20 : redPixels == 0 else {
                            throw ProbeFailure.message("Missing face/headphones color at real status button: \(name) dark=\(dark), visible=\(visible), red=\(redPixels), face=\(facePixels)")
                        }
                        guard !headphones || visible > idlePixels else { throw ProbeFailure.message("Headphones were dropped by MenuBarExtra") }
                        guard name != "ended" || visible == idlePixels else { throw ProbeFailure.message("Headphones did not disappear") }
                        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                        results.append(["state": name, "dark": dark, "template": image.isTemplate,
                                        "visible_pixels": visible, "red_pixels": redPixels, "face_pixels": facePixels])
                    }
                }
                try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("results.json"))
                print("PASS: real MenuBarExtra updates all five states; headphones and red survive; dark/light face remains visible.")
                NSApp.terminate(nil)
            } catch {
                fputs("FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    private func statusButtons() -> [NSStatusBarButton] {
        var buttons: [NSStatusBarButton] = []
        @MainActor func visit(_ view: NSView) {
            if let button = view as? NSStatusBarButton { buttons.append(button) }
            for child in view.subviews { visit(child) }
        }
        for window in NSApp.windows { if let content = window.contentView { visit(content) } }
        return buttons
    }

    private func render(_ image: NSImage, dark: Bool) throws -> NSBitmapImageRep {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw ProbeFailure.message("No bitmap context") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            image.draw(in: NSRect(x: 0, y: 0, width: 40, height: 40))
        }
        context.flushGraphics()
        return bitmap
    }
}

enum ProbeFailure: Error { case message(String) }

@main struct MenuBarIntegrationProbe: App {
    @NSApplicationDelegateAdaptor(MenuProbeDelegate.self) var delegate
    @StateObject private var state = MenuProbeState.shared
    var body: some Scene {
        MenuBarExtra { Text("Synthetic menu icon verification") } label: {
            MenuBarCatIcon(showHeadphones: state.headphones, red: state.red)
                .accessibilityLabel("Recorder menu integration probe")
        }
    }
}
