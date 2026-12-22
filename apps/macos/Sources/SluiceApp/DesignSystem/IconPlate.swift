import SwiftUI

/// The square a symbol sits in beside a name, as a system list's icon: the symbol alone in the
/// secondary ink, no tile behind it and no hue of its own.
struct IconPlate<Glyph: View>: View {
    var size: CGFloat = 40
    @ViewBuilder let glyph: Glyph

    var body: some View {
        glyph
            .foregroundStyle(DS.ink2)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The app icon's flow: one line that parts in two. A profile is how traffic parts.
struct FlowGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let fork = CGPoint(x: rect.minX + rect.width * 0.40, y: rect.midY)
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: fork)
        for y in [rect.minY, rect.maxY] {
            path.move(to: fork)
            path.addCurve(to: CGPoint(x: rect.maxX, y: y), control1: CGPoint(x: rect.minX + rect.width * 0.68, y: rect.midY),
                          control2: CGPoint(x: rect.minX + rect.width * 0.62, y: y))
        }
        return path
    }
}

