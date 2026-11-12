import AppKit
import SwiftUI

/// Build with DictationCatMark.swift; renders examples without opening a window or microphone.
@main struct CatPreview {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let output = root.appendingPathComponent(".local/cat-vector-preview")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let old = NSImage(contentsOf: root.appendingPathComponent("Assets/MenuBar/ListeningCatFilledTemplate.png"))!
        old.isTemplate = true
        try save(comparison(old: old), size: NSSize(width: 640, height: 244), to: output.appendingPathComponent("comparison.png"))
        try save(pill(size: 32), size: NSSize(width: 176, height: 48), to: output.appendingPathComponent("proposed-pill.png"))
        print(output.path)
    }

    @MainActor static func comparison(old: NSImage) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("작은 화면에서 읽히는 고양이").font(.system(size: 20, weight: .semibold))
            Text("176 × 48pt 창 · 실제 표시 크기 비교").font(.system(size: 12)).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("기존 · 그림 축소").font(.system(size: 13, weight: .medium))
                    HStack(spacing: 12) {
                        Image(nsImage: old).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 24, height: 24).foregroundStyle(.white.opacity(0.95))
                        waveform
                        close
                    }.padding(.horizontal, 14).frame(width: 176, height: 48).background(background, in: Capsule())
                    Text("얼굴과 털 무늬가 붙어 보임").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Text("A · 단순화 / 24pt").font(.system(size: 13, weight: .medium))
                    pill(size: 24)
                    Text("디테일을 줄여 표정 구분").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Text("B · 단순화 / 32pt").font(.system(size: 13, weight: .semibold))
                    pill(size: 32)
                    Text("추천 · 창 크기는 그대로").font(.system(size: 11, weight: .medium)).foregroundStyle(Color(red: 0.20, green: 0.42, blue: 0.33))
                }
            }
        }.padding(32).frame(width: 640, height: 244, alignment: .topLeading)
            .foregroundStyle(Color(red: 0.16, green: 0.20, blue: 0.18))
            .background(Color(red: 0.97, green: 0.98, blue: 0.96))
    }

    static let background = Color(red: 0.12, green: 0.19, blue: 0.16)
    @MainActor static func pill(size: CGFloat) -> some View {
        HStack(spacing: size == 32 ? 10 : 12) {
            DictationCatMark().frame(width: size, height: size)
            waveform
            close
        }.padding(.horizontal, size == 32 ? 12 : 14)
            .frame(width: 176, height: 48)
            .background(background, in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.1)) }
    }

    @MainActor static var waveform: some View {
        HStack(spacing: 3) {
            ForEach(Array([8.0, 14, 10, 18, 14, 10, 6].enumerated()), id: \.offset) { _, height in
                Capsule().fill(.white.opacity(0.8)).frame(width: 3, height: height)
            }
        }.frame(maxWidth: .infinity)
    }
    @MainActor static var close: some View {
        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(0.6)).frame(width: 20, height: 24)
    }

    @MainActor static func save<Content: View>(_ content: Content, size: NSSize, to url: URL) throws {
        let host = NSHostingView(rootView: content.environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No bitmap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("No PNG") }
        try png.write(to: url)
    }
}
