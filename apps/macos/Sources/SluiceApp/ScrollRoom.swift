import SwiftUI

extension View {
    /// Room for the overlay scroll bar. Sluice shows thin overlay bars everywhere (they float
    /// over the content while scrolling); a list whose rows run to its trailing edge (counts,
    /// shortcuts, buttons) would have them covered, so its content stops `width` short of the
    /// edge and the bar runs in that lane. Pages whose gutter is inside the scroll view, and
    /// lists that hide their bar (`nestedScroll()`), need none of this.
    func scrollBarRoom(_ width: CGFloat = 12) -> some View {
        contentMargins(.trailing, width, for: .scrollContent)
    }
}
