import SwiftUI

/// Drawn at the display size: broad ears, separated eyes, and no fine fur details.
struct DictationCatMark: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 32, y: size.height / 32)
            let ink = Color(red: 0.12, green: 0.22, blue: 0.19)
            let ear = Color(red: 0.66, green: 0.78, blue: 0.70)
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
            context.fill(head, with: .color(Color(red: 0.96, green: 0.97, blue: 0.92)))

            for mirrored in [false, true] {
                func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    CGPoint(x: mirrored ? 32 - x : x, y: y)
                }
                var innerEar = Path()
                innerEar.move(to: point(6.5, 6.7))
                innerEar.addLine(to: point(6.8, 12))
                innerEar.addQuadCurve(to: point(10, 10.3), control: point(8, 10.8))
                innerEar.closeSubpath()
                context.fill(innerEar, with: .color(ear))
            }
            for x: CGFloat in [9, 19.5] {
                context.fill(Path(ellipseIn: CGRect(x: x, y: 16, width: 3.5, height: 4)), with: .color(ink))
            }
            var nose = Path()
            nose.move(to: CGPoint(x: 14.5, y: 22))
            nose.addQuadCurve(to: CGPoint(x: 17.5, y: 22), control: CGPoint(x: 16, y: 21))
            nose.addQuadCurve(to: CGPoint(x: 16, y: 23.6), control: CGPoint(x: 17.5, y: 22.8))
            nose.addQuadCurve(to: CGPoint(x: 14.5, y: 22), control: CGPoint(x: 14.5, y: 22.8))
            context.fill(nose, with: .color(ink))
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
