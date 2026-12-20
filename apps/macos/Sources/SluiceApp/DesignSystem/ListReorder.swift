import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Reordering a list by dragging, the same way wherever rows can be moved (the rules page, the
/// batch editors). Where the rows would land is worked out from the pointer: over the upper half
/// of a row they go above it, over the lower half below it, so dragging up and dragging down
/// behave alike. The rows part there to open a slot with an insertion line in it; the rows being
/// dragged fade; a drag that starts on a selected row carries the whole selection.
enum ListReorder {
    /// The slot a pointer at `y` over row `index` points to (0 is above the first row,
    /// `count` below the last). `inset` is the room the open slot adds above the row, which
    /// belongs to the slot, not to the row's halves.
    static func gap(row index: Int, y: CGFloat, height: CGFloat, inset: CGFloat = 0) -> Int {
        let body = max(1, height - inset)
        return y - inset < body / 2 ? index : index + 1
    }

    /// `ids` with `moving` taken out (in their order) and put in at `gap`; nil when that is
    /// the order already.
    static func reordered(_ ids: [Int], moving: Set<Int>, gap: Int) -> [Int]? {
        let gap = min(max(0, gap), ids.count)
        let block = ids.filter(moving.contains)
        guard !block.isEmpty else { return nil }
        let before = ids[..<gap].filter { !moving.contains($0) }
        let after = ids[gap...].filter { !moving.contains($0) }
        let result = before + block + after
        return result == ids ? nil : result
    }

    /// What a drag carries: the ids it moves, as text, so a drop knows them without the drag
    /// session (a drag that left the list and came back has lost its view state).
    static func payload(_ ids: Set<Int>, list: String) -> String {
        "sluice-reorder:\(list):" + ids.sorted().map(String.init).joined(separator: ",")
    }

    static func ids(in payload: String, list: String) -> Set<Int>? {
        let prefix = "sluice-reorder:\(list):"
        guard payload.hasPrefix(prefix) else { return nil }
        return Set(payload.dropFirst(prefix.count).split(separator: ",").compactMap { Int($0) })
    }
}

/// The drag in progress over one list: which rows are being dragged (they fade) and the slot
/// they would go to (it opens). `session` keeps the dragged ids for the whole drag, even while
/// the pointer is outside the list.
struct ReorderState: Equatable {
    var dragging: Set<Int> = []
    var gap: Int?
    /// The row the pointer was last over; a drop exit clears the slot only if no other row
    /// took the pointer meanwhile (moving from one row to the next exits one, enters the other).
    fileprivate var lastRow: Int?
    /// The slot last judged, so moving within it does not judge it again (judging may rebuild
    /// the whole profile).
    fileprivate var probed: Int?
    fileprivate var session: Set<Int> = []

    /// Written out: with fileprivate members, Swift 6.3 (Xcode 26.6, CI 12-20) keeps the
    /// memberwise initialiser fileprivate, and the snapshot tests build a drag in progress.
    init(dragging: Set<Int> = [], gap: Int? = nil) {
        self.dragging = dragging
        self.gap = gap
    }
}

/// The room an open slot takes and the line drawn in it.
enum ReorderSlot {
    static let height: CGFloat = 12
}

/// The insertion line in an open slot: a short line in the system's focus colour with a ring at
/// its leading end, as lists on the Mac mark where a drop goes.
struct InsertionMarker: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(SystemMark.focus, lineWidth: 2).background(Circle().fill(DS.surface))
                .frame(width: 8, height: 8)
            Capsule().fill(SystemMark.focus).frame(height: 2)
        }
        .padding(.horizontal, 8)
        .frame(height: ReorderSlot.height)
        .accessibilityHidden(true)
    }
}

/// The image under the pointer while rows are dragged: the first row's words on a small card,
/// with how many rows go when there are several.
struct ReorderPreview: View {
    let title: String
    let count: Int
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: count > 1 ? "square.stack.3d.up.fill" : "line.3.horizontal")
                .font(DS.bodyStrong).foregroundStyle(DS.ink2)
            Text(verbatim: title).font(DS.code).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
            if count > 1 {
                Text(String(format: L("%lld 条"), count)).font(DS.captionStrong.monospacedDigit()).foregroundStyle(DS.ink2)
            }
        }
        .padding(.horizontal, 12).frame(height: 32)
        .frame(maxWidth: 320, alignment: .leading)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).fill(DS.surface))
        .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 1))
    }
}

/// One row of a reorderable list: it can be picked up (`moving` names what goes with it; nil
/// when the row stays put), takes drops, opens the slot above it (or below it, for the last
/// row) and fades while it is dragged.
struct ReorderRow: ViewModifier {
    let list: String
    let id: Int
    let index: Int
    let count: Int
    @Binding var state: ReorderState
    /// What a drag started on this row carries; nil: this row cannot be picked up.
    let moving: (() -> Set<Int>)?
    /// Whether the list takes drops now (unfiltered, editable).
    let accepts: Bool
    /// Whether rows `ids` may go to `gap` (and would change the order there).
    let allows: (_ ids: Set<Int>, _ gap: Int) -> Bool
    /// Moves `ids` to `gap`; false when it could not.
    let perform: (_ ids: Set<Int>, _ gap: Int) -> Bool
    let preview: (Set<Int>) -> ReorderPreview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat = 0

    private var opensAbove: Bool { state.gap == index }
    private var opensBelow: Bool { state.gap == count && index == count - 1 }

    func body(content: Content) -> some View {
        let row = content
            .opacity(state.dragging.contains(id) ? 0.35 : 1)
            .padding(.top, opensAbove ? ReorderSlot.height : 0)
            .padding(.bottom, opensBelow ? ReorderSlot.height : 0)
            .overlay(alignment: .top) { if opensAbove { InsertionMarker().transition(.opacity) } }
            .overlay(alignment: .bottom) { if opensBelow { InsertionMarker().transition(.opacity) } }
            .animation(reduceMotion ? nil : DS.spring, value: state.gap)
            .animation(reduceMotion ? nil : DS.highlight, value: state.dragging)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        if accepts {
            if let moving {
                row.onDrag {
                    let ids = moving()
                    state.session = ids; state.dragging = ids
                    return NSItemProvider(object: ListReorder.payload(ids, list: list) as NSString)
                } preview: { preview(moving()) }
                .onDrop(of: [.plainText], delegate: delegate)
            } else {
                row.onDrop(of: [.plainText], delegate: delegate)
            }
        } else {
            row
        }
    }

    private var delegate: ReorderDrop {
        ReorderDrop(list: list, index: index, height: height,
                    inset: opensAbove ? ReorderSlot.height : 0, state: $state, allows: allows, perform: perform)
    }
}

extension View {
    /// Makes this row of a list reorderable (`ReorderRow`).
    func reorderRow(list: String, id: Int, index: Int, count: Int, state: Binding<ReorderState>, accepts: Bool,
                    moving: (() -> Set<Int>)?, allows: @escaping (Set<Int>, Int) -> Bool,
                    perform: @escaping (Set<Int>, Int) -> Bool, preview: @escaping (Set<Int>) -> ReorderPreview) -> some View {
        modifier(ReorderRow(list: list, id: id, index: index, count: count, state: state, moving: moving, accepts: accepts,
                            allows: allows, perform: perform, preview: preview))
    }
}

private struct ReorderDrop: DropDelegate {
    let list: String
    let index: Int
    let height: CGFloat
    let inset: CGFloat
    @Binding var state: ReorderState
    let allows: (Set<Int>, Int) -> Bool
    let perform: (Set<Int>, Int) -> Bool

    func validateDrop(info: DropInfo) -> Bool { !state.session.isEmpty && info.hasItemsConforming(to: [.plainText]) }

    func dropEntered(info: DropInfo) { point(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        point(info)
        return DropProposal(operation: state.gap == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        let row = index
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            guard state.lastRow == row else { return }
            state.gap = nil; state.lastRow = nil; state.probed = nil; state.dragging = []
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let ids = state.session, gap = state.gap
        state = ReorderState()
        guard let gap, !ids.isEmpty else { return false }
        return perform(ids, gap)
    }

    /// Writes only what changed: the list redraws when the slot moves, not on every pointer move.
    private func point(_ info: DropInfo) {
        if state.lastRow != index { state.lastRow = index }
        if state.dragging.isEmpty { state.dragging = state.session }
        let gap = ListReorder.gap(row: index, y: info.location.y, height: height, inset: inset)
        guard state.probed != gap else { return }
        state.probed = gap
        let next = allows(state.session, gap) ? gap : nil
        if state.gap != next { state.gap = next }
    }
}
