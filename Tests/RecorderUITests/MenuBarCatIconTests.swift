import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp

final class MenuBarCatIconTests: XCTestCase {
    @MainActor func testHeadphonesPreserveRedAndFaceContrastOnLightAndDarkBars() throws {
        _ = NSApplication.shared
        XCTAssertTrue(MenuBarIcon.image.isTemplate)
        XCTAssertTrue(MenuBarIcon.headphones.isTemplate)
        XCTAssertFalse(MenuBarIcon.redHeadphones.isTemplate, "macOS must not replace red with template tint")
        XCTAssertTrue(MenuBarIcon.defaultRecordingImage.isTemplate)
        XCTAssertFalse(MenuBarIcon.redRecordingImage.isTemplate)
        XCTAssertTrue(MenuBarIcon.statusImage(showHeadphones: false, red: true) === MenuBarIcon.image)
        for dark in [false, true] {
            var counts: [String: Int] = [:]
            for (name, headphones, red) in [("idle", false, false), ("default", true, false), ("red", true, true)] {
                let host = NSHostingView(rootView: MenuBarCatIcon(showHeadphones: headphones, red: red)
                    .foregroundStyle(dark ? Color.white : .black)
                    .frame(width: 40, height: 40).background(dark ? Color.black : .white)
                    .environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                var colored = 0
                var visible = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                        if color.redComponent > color.greenComponent + 0.25 && color.redComponent > color.blueComponent + 0.25 {
                            colored += 1
                        }
                        let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                        if dark ? brightness > 0.15 : brightness < 0.85 { visible += 1 }
                    }
                }
                if red { XCTAssertGreaterThan(colored, 10, "The red headphone layer must survive the real SwiftUI composition") }
                else { XCTAssertEqual(colored, 0) }
                XCTAssertGreaterThan(visible, 20, "Face and headphones must contrast with either menu background")
                counts[name] = visible
                if let path = ProcessInfo.processInfo.environment["RECORDER_INTERFACE_SNAPSHOTS"] {
                    let directory = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: directory.appendingPathComponent("menu-cat-\(dark ? "dark" : "light")-\(name).png"))
                }
            }
            XCTAssertGreaterThan(try XCTUnwrap(counts["default"]), try XCTUnwrap(counts["idle"]),
                                 "The headphones must disappear when recording ends")
        }
    }
}
