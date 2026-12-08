import SwiftUI

/// An optional extension's page in the main window (侧栏 → 扩展): Token 用量 or 账号切换, each for
/// ChatGPT or Claude, the app chosen in the toolbar and kept for both pages (design-system.md 7.3).
/// Turned on and off in 设置 → 扩展; while off the page is not in the sidebar.
struct ExtensionPageView: View {
    let part: ExtensionPart
    @AppStorage("extensions.tool") private var tool = ExtensionPage.chatGPT

    var body: some View {
        // The system's grouped form fills the page and scrolls itself (design-system.md 7.3).
        ExtensionsView(part: part, tool: tool)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .paneHeader {
            PaneHeader(title: part == .tokens ? Pane.tokenUsage.title : Pane.accounts.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageChoice(id: "extensions.\(part.rawValue).tool", title: "应用",
                   options: [(ExtensionPage.chatGPT, "ChatGPT"), (ExtensionPage.claude, "Claude")],
                   selection: $tool, expanded: true,
                   help: part == .tokens ? "Codex 或 Claude Code 的 Token 用量" : "ChatGPT 或 Claude 桌面端的账号",
                   symbol: "app.badge")
    }
}
