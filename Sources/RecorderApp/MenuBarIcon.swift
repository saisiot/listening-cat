import AppKit
import SwiftUI

@MainActor enum MenuBarIcon {
    static let recordingRed = Color(red: 0.95, green: 0.27, blue: 0.25)
    static let image = make(.face)
    static let headphones = make(.headphones)
    static let redHeadphones = make(.headphones, red: true)
    static let defaultRecordingImage = composite(red: false)
    static let redRecordingImage = composite(red: true)

    /// MenuBarExtra extracts one Image; it does not preserve a stack of image layers.
    static func statusImage(showHeadphones: Bool, red: Bool) -> NSImage {
        guard showHeadphones else { return image }
        return red ? redRecordingImage : defaultRecordingImage
    }

    private static func composite(red: Bool) -> NSImage {
        let result = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            image.draw(in: rect)
            if red {
                // Resolve at draw time in the status button's appearance, including dark bars.
                NSColor.labelColor.setFill()
                rect.fill(using: .sourceAtop)
            }
            (red ? redHeadphones : headphones).draw(in: rect)
            return true
        }
        result.isTemplate = !red
        if red { result.cacheMode = .never }
        result.accessibilityDescription = "낮말은고양이가듣고"
        return result
    }

    /// Rasterize the three vector layers once. Only the red overlay bypasses template tint.
    private static func make(_ layer: MenuBarCatArtwork.Layer, red: Bool = false) -> NSImage {
        let renderer = ImageRenderer(content: MenuBarCatArtwork(layer: layer)
            .foregroundStyle(red ? recordingRed : .black).frame(width: 20, height: 20))
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage(systemSymbolName: layer == .face ? "cat" : "headphones",
            accessibilityDescription: "낮말은고양이가듣고")!
        image.size = NSSize(width: 20, height: 20)
        image.isTemplate = !red
        image.accessibilityDescription = "낮말은고양이가듣고"
        return image
    }
}

@MainActor struct MenuBarCatIcon: View {
    let showHeadphones: Bool
    let red: Bool

    var body: some View {
        Image(nsImage: MenuBarIcon.statusImage(showHeadphones: showHeadphones, red: red))
            .renderingMode(showHeadphones && red ? .original : .template)
            .frame(width: 20, height: 20)
            .accessibilityElement(children: .ignore)
    }
}
