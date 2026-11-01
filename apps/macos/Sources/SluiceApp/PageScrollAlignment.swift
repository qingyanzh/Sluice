import SwiftUI

struct PageChromeInset: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct PageViewportWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct PageOuterWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct PageScrollInset: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    fileprivate var pageScrollInset: CGFloat {
        get { self[PageScrollInset.self] }
        set { self[PageScrollInset.self] = newValue }
    }
}
private struct PageScrollAlignment: ViewModifier {
    @State private var viewport: CGFloat = 0
    @State private var outer: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .environment(\.pageScrollInset, viewport > 0 ? max(0, outer - viewport) : 0)
            .preference(key: PageChromeInset.self, value: viewport > 0 ? max(0, outer - viewport) : 0)
            .background { GeometryReader { Color.clear.preference(key: PageOuterWidth.self, value: $0.size.width) } }
            .onPreferenceChange(PageViewportWidth.self) { if viewport != $0 { viewport = $0 } }
            .onPreferenceChange(PageOuterWidth.self) { if outer != $0 { outer = $0 } }
    }
}
private struct AlignedPageScrollInset: ViewModifier {
    @Environment(\.pageScrollInset) private var inset
    func body(content: Content) -> some View { content.padding(.trailing, inset) }
}
extension View {
    /// Report the real scroll viewport after padding. This handles overlay bars,
    /// always-visible bars, and bars disappearing when the content becomes short.
    func pageScrollContent() -> some View {
        frame(maxWidth: .infinity)
            .background { GeometryReader { Color.clear.preference(key: PageViewportWidth.self, value: $0.size.width) } }
    }
    func alignPageScrollContent() -> some View { modifier(PageScrollAlignment()) }
    func alignedWithPageScroll() -> some View { modifier(AlignedPageScrollInset()) }
}
