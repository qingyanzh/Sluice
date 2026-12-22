// Renders the desktop widgets outside the desktop, for review (scripts/ui/widgets.sh): every size
// of both widgets, light and dark, from fixed data close to a real day. The views are the
// widget's own (apps/macos/Sources/SluiceWidget), compiled with -D WIDGET_RENDER.
import AppKit
import SluiceWidgetShared
import SwiftUI
import WidgetKit

@main
struct WidgetRender {
    /// An app's icon as the app writes it (`WidgetFeed.icon`); nil where this Mac has no such app.
    static func icon(_ app: String) -> Data? {
        let path = ["/Applications/\(app).app", "/System/Applications/\(app).app"].first { FileManager.default.fileExists(atPath: $0) }
        guard let path, let image = NSWorkspace.shared.icon(forFile: path).bestRepresentation(for: NSRect(x: 0, y: 0, width: 64, height: 64), context: nil, hints: nil),
              let drawn = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: drawn).representation(using: .png, properties: [:])
    }

    @MainActor static func main() throws {
        let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "widget-render")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let now = Date()
        var words = WidgetSnapshot.Words()
        words.left = "剩余"
        words.resets = "%@ 重置"
        words.locale = "zh-Hans"
        let snapshot = WidgetSnapshot(
            written: now,
            guardStatus: GuardWidgetSnapshot(
                title: "守护中", subline: "4 个服务 · 断网保护已开启", symbol: "checkmark.shield.fill", tone: .ok, refusals: 436,
                services: [.init(id: "claude", name: "Claude / Duet", word: "已核实", tone: .ok, icon: icon("Claude")),
                           .init(id: "gemini", name: "Gemini", word: "已核实", tone: .ok, icon: icon("Google Chrome")),
                           .init(id: "meta", name: "Meta Muse", word: "已核实", tone: .ok, icon: icon("Safari")),
                           .init(id: "chatgpt", name: "ChatGPT", word: "已核实", tone: .ok, icon: icon("ChatGPT"))],
                latest: [], quietLine: "均因出口未验证而暂停"),
            accounts: AccountsWidgetSnapshot(services: [
                .init(id: "chatgpt", name: "ChatGPT", account: "a•••6@gmail.com", plan: "plus", status: nil,
                      quotas: [.init(title: "5 小时", remaining: 9, resetsAt: now.addingTimeInterval(3600 * 26), tone: .problem),
                               .init(title: "本周", remaining: 96, resetsAt: now.addingTimeInterval(86400 * 6), tone: .accent)]),
                .init(id: "claude", name: "Claude", account: "a•••9@gmail.com", plan: "Pro", status: nil,
                      quotas: [.init(title: "5 小时", remaining: 100, resetsAt: nil, tone: .accent),
                               .init(title: "本周", remaining: 79, resetsAt: now.addingTimeInterval(86400 * 5), tone: .accent)]),
            ]),
            words: words)
        let entry = SnapshotEntry(date: now, snapshot: snapshot)
        let sizes: [(WidgetFamily, String, CGSize)] = [(.systemSmall, "small", CGSize(width: 170, height: 170)),
                                                       (.systemMedium, "medium", CGSize(width: 364, height: 170)),
                                                       (.systemLarge, "large", CGSize(width: 364, height: 382)),
                                                       // The large card as the desktop drew it on
                                                       // the user's Mac: about square.
                                                       (.systemLarge, "large-square", CGSize(width: 344, height: 344))]
        for dark in [false, true] {
            for (family, name, size) in sizes {
                for kind in ["accounts", "guard"] {
                    let content: AnyView = kind == "accounts" ? AnyView(AccountsWidgetView(entry: entry, family: family))
                                                              : AnyView(GuardWidgetView(entry: entry, family: family))
                    let card = content
                        .padding(16)
                        .frame(width: size.width, height: size.height)
                        // Clipped as the desktop clips it: content that does not fit shows cut.
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .background(dark ? Color(white: 0.17) : Color(white: 0.965), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .padding(24)
                        .background(LinearGradient(colors: [Color(red: 0.32, green: 0.24, blue: 0.85), Color(red: 0.1, green: 0.25, blue: 0.7)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing))
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let renderer = ImageRenderer(content: card)
                    renderer.scale = 2
                    guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
                    try png.write(to: out.appendingPathComponent("\(kind)-\(name)-\(dark ? "dark" : "light").png"))
                }
            }
        }
        print("wrote \(out.path)")
    }
}
