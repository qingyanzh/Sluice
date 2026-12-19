import SwiftUI

/// A small plate under a white glyph, as an app's icon: a judgement's mark, a profile, a
/// subscription. One shape, a quiet light from above and a fine edge; the hue says what it is.
struct IconPlate<Glyph: View>: View {
    let tone: PlateTone
    var size: CGFloat = 40
    @ViewBuilder let glyph: Glyph

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        glyph
            .foregroundStyle(Color.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [tone.top, tone.bottom], startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                                        lineWidth: 0.75))
            .accessibilityHidden(true)
    }
}

/// A plate's two shades, the same in light and dark: an icon keeps its colour.
struct PlateTone: Equatable {
    let top: Color
    let bottom: Color

    private init(_ top: UInt32, _ bottom: UInt32) {
        func color(_ v: UInt32) -> Color {
            Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
        }
        self.top = color(top); self.bottom = color(bottom)
    }

    // Judgements (`Verdict.plate`).
    static let green = PlateTone(0x46C248, 0x249A31)
    static let amber = PlateTone(0xF3AE43, 0xD6841A)
    static let red = PlateTone(0xF06C66, 0xD4423E)
    static let grey = PlateTone(0xA2A8B1, 0x7A828D)
    // Profiles.
    static let blue = PlateTone(0x4E86EC, 0x2A5BC4)
    static let indigo = PlateTone(0x7A6BF0, 0x3F5FD6)

    /// The hues a subscription can have: apart from each other and from the judgements' three.
    private static let sources = [blue, PlateTone(0x8A78E8, 0x5E4BC8), PlateTone(0x35B5B0, 0x1F8C93),
                                  PlateTone(0xE5738F, 0xC44C70), PlateTone(0x6E8298, 0x4D6076), PlateTone(0xB57BE0, 0x8A4DBB)]
    /// A subscription's own hue, from its name: the same on every page and after every launch
    /// (`Hasher` is seeded anew each time, so it is summed by hand).
    static func source(_ name: String) -> PlateTone {
        sources[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % sources.count]
    }
}

extension Verdict {
    var plate: PlateTone {
        switch self {
        case .ok: .green
        case .attention: .amber
        case .problem: .red
        case .neutral, .checking: .grey
        }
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

/// A subscription's icon: its name's first letter or character on its own hue, so several are
/// told apart at a glance; they all wore one antenna before.
struct SourceBadge: View {
    let name: String
    var size: CGFloat = 20
    var body: some View {
        IconPlate(tone: .source(name), size: size) {
            Text(verbatim: Self.initial(name)).font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
        }
    }
    /// The first letter, digit or character; marks and emoji in front (“🚀 Fast”) are passed over.
    static func initial(_ name: String) -> String {
        (name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() }) ?? "•"
    }
}
