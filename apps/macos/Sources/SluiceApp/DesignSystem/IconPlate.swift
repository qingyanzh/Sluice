import SwiftUI

/// A small plate under a glyph, as a system list's icon: one quiet neutral tile for every kind
/// (a judgement, a profile, a subscription); only a judgement's glyph wears its colour. The
/// gradient tiles in many hues read as loud and cheap (user 12-19: “彩色图标很难看 不高级”).
struct IconPlate<Glyph: View>: View {
    let tone: PlateTone
    var size: CGFloat = 40
    @ViewBuilder let glyph: Glyph

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        glyph
            .foregroundStyle(tone.glyph)
            .frame(width: size, height: size)
            .background(.quaternary, in: shape)
            .accessibilityHidden(true)
    }
}

/// What a plate's glyph is drawn in: a judgement's colour, or the secondary ink for the rest.
struct PlateTone: Equatable {
    let glyph: Color

    // Judgements (`Verdict.plate`).
    static let green = PlateTone(glyph: Verdict.ok.color)
    static let amber = PlateTone(glyph: Verdict.attention.color)
    static let red = PlateTone(glyph: Verdict.problem.color)
    static let grey = PlateTone(glyph: DS.ink2)
    // Profiles: no hue of their own.
    static let blue = PlateTone(glyph: DS.ink2)
    static let indigo = PlateTone(glyph: DS.ink2)

    /// Every subscription the same: told apart by its letter, not by a colour.
    static func source(_ name: String) -> PlateTone { grey }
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
