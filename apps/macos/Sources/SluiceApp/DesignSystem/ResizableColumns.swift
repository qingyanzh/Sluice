import SwiftUI

enum ColumnSizing {
    static func shares(in data: Data, key: String, fallback: [CGFloat]) -> [CGFloat] {
        guard let saved = try? JSONDecoder().decode([String: [CGFloat]].self, from: data)[key],
              saved.count == fallback.count, saved.allSatisfy({ $0.isFinite && $0 > 0 }), abs(saved.reduce(0, +) - 1) < 0.01 else { return fallback }
        return saved
    }
    static func resize(_ shares: [CGFloat], divider: Int, delta: CGFloat, available: CGFloat) -> [CGFloat] {
        guard available > 0, shares.indices.contains(divider), shares.indices.contains(divider + 1), delta.isFinite else { return shares }
        var result = shares
        let pair = shares[divider] + shares[divider + 1]
        let minimum = min(60 / available, pair / 2)
        result[divider] = max(minimum, min(pair - minimum, shares[divider] + delta / available))
        result[divider + 1] = pair - result[divider]
        return result
    }
    static func saving(_ shares: [CGFloat], key: String, in data: Data) -> Data {
        var saved = (try? JSONDecoder().decode([String: [CGFloat]].self, from: data)) ?? [:]
        saved[key] = shares
        return (try? JSONEncoder().encode(saved)) ?? data
    }
}

struct ColumnResizeHandle: View {
    var resize: (CGFloat) -> Void
    var reset: () -> Void
    @State private var last: CGFloat = 0
    var body: some View {
        Rectangle().fill(DS.stroke).frame(width: 1, height: 18)
            .frame(width: 12, height: 28).contentShape(Rectangle())
            .onHover { inside in (inside ? NSCursor.resizeLeftRight : NSCursor.arrow).set() }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in resize(value.translation.width - last); last = value.translation.width }
                .onEnded { _ in last = 0 })
            .onTapGesture(count: 2, perform: reset)
            .appHelp("拖动调整列宽，双击恢复默认")
            .accessibilityLabel("调整列宽")
    }
}
