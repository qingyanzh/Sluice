import SwiftUI

enum ProfileSheetRequest { case create, createCustom }

extension ProfileKind {
    /// The symbol a profile of this kind wears everywhere it is listed.
    var symbol: String {
        switch self {
        case .custom: "slider.horizontal.3"
        case .smart: "sparkles"
        }
    }

    /// The kind in one word, after the running state in the sidebar's profile row.
    var shortTitle: String {
        switch self {
        case .custom: L("自定义")
        case .smart: L("智能")
        }
    }

    var caption: String {
        switch self {
        case .custom: L("自定义配置")
        case .smart: L("智能 · 自动更新")
        }
    }
}

/// A profile's badge: its kind's symbol, white on a fixed system colour, like an app's own
/// icon. Not the accent: that marks selection,
/// switches and links only, and follows the person's choice (design-system.md 6.4).
struct ProfileBadge: View {
    let kind: ProfileKind
    var size: CGFloat = 28
    @Environment(\.onHero) private var onHero
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        if onHero {
            Image(systemName: kind.symbol).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.white.opacity(0.2), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.3), lineWidth: 0.5))
        } else {
            badge(shape)
        }
    }

    private func badge(_ shape: RoundedRectangle) -> some View {
        let blue = Color(nsColor: .systemBlue)
        return Image(systemName: kind.symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(kind == .custom ? AnyShapeStyle(blue) : AnyShapeStyle(LinearGradient(
                colors: [DS.violet, blue], startPoint: .topLeading, endPoint: .bottomTrailing)), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
    }
}

/// The new-profile sheet, asked for from the menus, ⌘K and the guide (`Core.requestedProfileSheet`).
struct NewProfileSheetHost: ViewModifier {
    @Environment(Core.self) private var core
    @State private var creating: NewProfileMode?

    private struct SheetMode: Identifiable {
        let mode: NewProfileMode
        var id: Int { mode == .smart ? 0 : 1 }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: core.requestedProfileSheet) { _, request in
                guard let request else { return }
                core.requestedProfileSheet = nil
                creating = request == .createCustom ? .custom : .smart
            }
            .sheet(item: Binding(get: { creating.map(SheetMode.init) }, set: { creating = $0?.mode })) { item in
                NewProfileSheet(initialMode: item.mode)
            }
    }
}
