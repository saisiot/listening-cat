import AppKit
import SwiftUI

/// Quiet native surfaces with one accent; respects the system light/dark appearance.
enum RecorderStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(calibratedRed: 0.48, green: 0.73, blue: 0.61, alpha: 1)
            : NSColor(calibratedRed: 0.20, green: 0.42, blue: 0.33, alpha: 1)
    })
    static let background = Color(nsColor: .textBackgroundColor)
    static let sidebar = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(calibratedWhite: 0.13, alpha: 1)
            : NSColor(calibratedRed: 0.96, green: 0.97, blue: 0.96, alpha: 1)
    })
}

struct RecorderPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 14).padding(.vertical, 7)
            .foregroundStyle(isEnabled ? Color(nsColor: .textBackgroundColor) : .secondary)
            .background(isEnabled ? RecorderStyle.accent.opacity(configuration.isPressed ? 0.8 : 1)
                        : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Disabled navigation still contains readable record metadata and timestamps.
struct RecorderReadableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}
