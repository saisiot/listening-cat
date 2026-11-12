import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Alternative: keep the cat steady and alternate only the headphones' color.
struct HeadphoneCatProposal: View {
    let red: Bool
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            var head = Path()
            head.move(to: CGPoint(x: 6, y: 17))
            head.addLine(to: CGPoint(x: 6, y: 10))
            head.addQuadCurve(to: CGPoint(x: 8, y: 9.5), control: CGPoint(x: 6, y: 8))
            head.addLine(to: CGPoint(x: 11.5, y: 13))
            head.addQuadCurve(to: CGPoint(x: 20.5, y: 13), control: CGPoint(x: 16, y: 12))
            head.addLine(to: CGPoint(x: 24, y: 9.5))
            head.addQuadCurve(to: CGPoint(x: 26, y: 10), control: CGPoint(x: 26, y: 8))
            head.addLine(to: CGPoint(x: 26, y: 17))
            head.addCurve(to: CGPoint(x: 16, y: 30), control1: CGPoint(x: 30, y: 27), control2: CGPoint(x: 25, y: 30))
            head.addCurve(to: CGPoint(x: 6, y: 17), control1: CGPoint(x: 7, y: 30), control2: CGPoint(x: 2, y: 27))
            head.closeSubpath()
            context.stroke(head, with: .foreground, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            for x: CGFloat in [10, 19] {
                context.fill(Path(ellipseIn: CGRect(x: x, y: 20, width: 3, height: 3.5)), with: .foreground)
            }
            context.fill(Path(ellipseIn: CGRect(x: 14.8, y: 25, width: 2.4, height: 1.8)), with: .foreground)
            let headphoneColor: GraphicsContext.Shading = red
                ? .color(Color(red: 0.95, green: 0.27, blue: 0.25)) : .foreground
            var band = Path()
            band.move(to: CGPoint(x: 2.5, y: 18))
            band.addLine(to: CGPoint(x: 2.5, y: 13))
            band.addCurve(to: CGPoint(x: 29.5, y: 13), control1: CGPoint(x: 2.5, y: -1), control2: CGPoint(x: 29.5, y: -1))
            band.addLine(to: CGPoint(x: 29.5, y: 18))
            context.stroke(band, with: headphoneColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            for x: CGFloat in [0.5, 27] {
                context.fill(Path(roundedRect: CGRect(x: x, y: 16, width: 4.5, height: 9), cornerRadius: 2), with: headphoneColor)
            }
        }
    }
}

/// Proposed menu glyph only. Does not change the running app or the shipped menu icon.
struct MenuCatProposal: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            var head = Path()
            head.move(to: CGPoint(x: 4.5, y: 13))
            head.addLine(to: CGPoint(x: 4, y: 4.5))
            head.addQuadCurve(to: CGPoint(x: 6.5, y: 3.5), control: CGPoint(x: 4, y: 2))
            head.addLine(to: CGPoint(x: 11, y: 8))
            head.addQuadCurve(to: CGPoint(x: 21, y: 8), control: CGPoint(x: 16, y: 6.5))
            head.addLine(to: CGPoint(x: 25.5, y: 3.5))
            head.addQuadCurve(to: CGPoint(x: 28, y: 4.5), control: CGPoint(x: 28, y: 2))
            head.addLine(to: CGPoint(x: 27.5, y: 13))
            head.addCurve(to: CGPoint(x: 16, y: 29), control1: CGPoint(x: 33, y: 23), control2: CGPoint(x: 27, y: 29))
            head.addCurve(to: CGPoint(x: 4.5, y: 13), control1: CGPoint(x: 5, y: 29), control2: CGPoint(x: -1, y: 23))
            head.closeSubpath()
            context.stroke(head, with: .foreground, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
            for x: CGFloat in [9, 19.5] {
                context.fill(Path(ellipseIn: CGRect(x: x, y: 16, width: 3.5, height: 4)), with: .foreground)
            }
            context.fill(Path(ellipseIn: CGRect(x: 14.5, y: 22, width: 3, height: 2)), with: .foreground)
        }
    }
}

@main struct MenuCatPreview {
    static let headphones = CommandLine.arguments.contains("--headphones")
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(headphones ? ".local/headphone-cat-preview" : ".local/menu-cat-preview")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let destination = CGImageDestinationCreateWithURL(output.appendingPathComponent("listening.gif") as CFURL,
            UTType.gif.identifier as CFString, headphones ? 2 : 32, nil)!
        CGImageDestinationSetProperties(destination,
            [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for index in 0..<(headphones ? 2 : 32) {
            let angle = sin(Double(index) / 32 * 2 * .pi) * 10
            let bitmap = render(proposal(angle: angle, red: index == 0))
            CGImageDestinationAddImage(destination, bitmap.cgImage!,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: headphones ? 0.8 : 1.0 / 12]] as CFDictionary)
            if index == 0 {
                try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("poster.png"))
            }
        }
        guard CGImageDestinationFinalize(destination) else { fatalError("GIF encoding failed") }
        print(output.path)
    }

    @MainActor static func proposal(angle: Double, red: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(headphones ? "메뉴바 · 헤드폰으로 녹음 상태 표시" : "메뉴바 · 고개를 기울이며 듣는 고양이").font(.system(size: 20, weight: .semibold))
            Text(headphones ? "빨강 0.8초 → 기본색 0.8초 · 1.6초 주기 · 고양이는 고정" : "20pt 단색 윤곽 · 기존과 같은 2.7초 주기 · 듣는 동안만 움직임")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                menu(dark: false, angle: angle, red: red)
                menu(dark: true, angle: angle, red: red)
            }
            HStack(spacing: 20) {
                glyph(angle: angle, red: red).frame(width: 64, height: 64)
                    .foregroundStyle(Color(red: 0.16, green: 0.24, blue: 0.20))
                    .frame(width: 80, height: 80)
                VStack(alignment: .leading, spacing: 8) {
                    Text("확대 보기").font(.system(size: 13, weight: .semibold))
                    Text(headphones ? "고양이 표정은 유지 · 헤드폰만 색 전환\n녹음·받아쓰기 중 점멸 / 일시정지는 기본색 고정" : "윤곽과 큰 눈만 남겨 작아도 또렷하게\n일시정지·전사 처리 중에는 정면에서 멈춤")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }.padding(28).frame(width: 640, height: 272, alignment: .topLeading)
            .foregroundStyle(Color(red: 0.16, green: 0.20, blue: 0.18))
            .background(Color(red: 0.97, green: 0.98, blue: 0.96))
    }

    @MainActor @ViewBuilder static func glyph(angle: Double, red: Bool) -> some View {
        if headphones { HeadphoneCatProposal(red: red) }
        else { MenuCatProposal().rotationEffect(.degrees(angle)) }
    }

    @MainActor static func menu(dark: Bool, angle: Double, red: Bool) -> some View {
        HStack(spacing: 18) {
            Text(dark ? "어두운 메뉴바" : "밝은 메뉴바").font(.system(size: 11))
            Spacer()
            glyph(angle: angle, red: red).scaleEffect(headphones ? 1 : 0.875).frame(width: 20, height: 20)
            Image(systemName: "wifi").font(.system(size: 12))
            Image(systemName: "battery.100").font(.system(size: 14))
        }.padding(.horizontal, 14).frame(width: 280, height: 34)
            .foregroundStyle(dark ? Color.white : Color.black.opacity(0.85))
            .background(dark ? Color(white: 0.16) : Color(white: 0.89), in: RoundedRectangle(cornerRadius: 8))
    }

    @MainActor static func render<Content: View>(_ content: Content) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: content.environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 272)
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
}
