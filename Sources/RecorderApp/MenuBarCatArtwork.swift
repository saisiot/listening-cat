import SwiftUI

/// Separate layers preserve macOS template tint for the face and a true red recording accent.
struct MenuBarCatArtwork: View {
    enum Layer { case face, headphones }
    let layer: Layer
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            if layer == .face {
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
            } else {
                let headphoneColor: GraphicsContext.Shading = .foreground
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
}
