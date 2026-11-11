import Foundation

enum AccountExtensionKind {
    case codex, claude

    var identifier: String { self == .codex ? "codex-desktop" : "claude-desktop" }
    var executableName: String { self == .codex ? "SluiceCodexExtension" : "SluiceClaudeExtension" }
    var locationKey: String { "extensions.\(identifier).installDirectory" }
    var enabledKey: String { "extensions.\(identifier).enabled" }
    var feed: URL { URL(string: "https://sluice.top/extensions/\(identifier)/manifest.json")! }
    var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sluice/Extensions/\(identifier)")
    }

    func directory(in parent: URL) -> URL {
        parent.lastPathComponent == identifier ? parent : parent.appendingPathComponent(identifier, isDirectory: true)
    }

    func trusts(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == feed.host && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && url.path.hasPrefix("/extensions/\(identifier)/")
            && !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }
}

enum ChatGPTAccountCopy {
    // Installed workers can outlive a Sluice update. Match their known desktop messages
    // without renaming Codex CLI, configuration, or the Codex quota itself.
    private static let desktopMessages = [
        "请先在 Codex 桌面应用中登录，再保存当前账号。": "请先在 ChatGPT 桌面端登录，再保存当前账号",
        "请先退出 Codex 桌面应用和正在运行的 Codex CLI，再切换账号。": "请先退出 ChatGPT 并结束独立的 Codex CLI 任务，再切换账号",
        "请先退出 Codex 桌面应用和正在运行的 Codex CLI，再添加账号": "请先退出 ChatGPT 并结束独立的 Codex CLI 任务，再添加账号",
        "Codex 已重新启动，已取消切换。": "ChatGPT 已重启，切换已取消",
        "Codex 已重新启动，已取消添加账号": "ChatGPT 已重启，添加账号已取消",
        "未找到 Codex 数据目录，请先启动并登录 Codex。": "未找到登录数据目录，请打开 ChatGPT 并登录",
        "未找到 Codex 桌面应用，请先安装 Codex。": "请先安装 ChatGPT 桌面端",
        "未找到 Codex 桌面应用内的命令行组件，请先安装或更新 Codex。": "缺少账号管理组件，请安装或更新 ChatGPT 桌面端",
        "无法启动 Codex 的账号接口，请更新 Codex 后重试。": "无法启动账号服务，请更新 ChatGPT 后重试",
        "Codex 账号接口已退出或超时，请稍后重试。": "账号服务已退出或超时，请稍后重试",
        "Codex 账号接口返回了不兼容的数据，请更新扩展。": "账号服务返回的数据不兼容，请更新扩展",
        "Codex 无法完成账号请求，请检查授权、网络和客户端版本。": "账号请求失败，请检查授权、网络和 ChatGPT 版本",
        "Codex 未返回有效的官方登录地址。": "未获取到有效的官方登录地址",
        "当前仅支持 ChatGPT 账号的文件凭据，请先在 Codex 中登录。": "请先在 ChatGPT 桌面端登录，再保存当前账号",
    ]

    static func workerMessage(_ message: String) -> String {
        desktopMessages[message] ?? message
    }
}
