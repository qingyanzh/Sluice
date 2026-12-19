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

/// A profile's badge: the app icon's flow on a plate, with a spark on one kept by a template.
struct ProfileBadge: View {
    let kind: ProfileKind
    var size: CGFloat = 28
    var body: some View {
        IconPlate(tone: kind == .custom ? .blue : .indigo, size: size) {
            ZStack {
                FlowGlyph().stroke(style: StrokeStyle(lineWidth: max(1.25, size * 0.075), lineCap: .round, lineJoin: .round))
                    .frame(width: size * 0.5, height: size * 0.3)
                if kind != .custom {
                    Image(systemName: "sparkle").font(.system(size: size * 0.2, weight: .bold)).offset(x: -size * 0.14, y: -size * 0.19)
                }
            }
        }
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
