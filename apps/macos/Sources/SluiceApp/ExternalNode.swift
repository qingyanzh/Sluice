import AppKit
import SwiftUI

/// A node whose traffic a program of the user's carries (`Name = external, exec=…, args=…,
/// socks-port=…`, `src/external.rs`): the core starts the program when the node is first
/// used and sends the node's connections to its SOCKS5 port on 127.0.0.1.
///
/// Only added here, into the node library: subscriptions and pasted text cannot bring one in
/// (the core refuses it there, `node-type:external`), so nothing fetched makes Sluice run a
/// program.
struct ExternalNode: Equatable {
    var name = ""
    /// Absolute path to the program.
    var exec = ""
    /// Arguments as a shell would split them (quotes keep spaces; no expansion).
    var args = ""
    var port = 1080
    var udp = true

    /// The node in a `[Proxy]` line, or nil when the line is not an external node.
    init?(line: String) {
        guard let equal = line.firstIndex(of: "=") else { return nil }
        let fields = Self.fields(String(line[line.index(after: equal)...]))
        guard fields.first?.lowercased() == "external" else { return nil }
        name = StructuredConfig.trim(String(line[..<equal]))
        port = 0
        for field in fields.dropFirst() {
            guard let eq = field.firstIndex(of: "=") else { continue }
            let key = field[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = Self.unquote(field[field.index(after: eq)...].trimmingCharacters(in: .whitespaces))
            switch key {
            case "exec": exec = value
            case "args": args = value
            case "socks-port": port = Int(value) ?? 0
            case "udp": udp = !["false", "0"].contains(value.lowercased())
            default: break
            }
        }
    }

    init(name: String = "", exec: String = "", args: String = "", port: Int = 1080, udp: Bool = true) {
        self.name = name; self.exec = exec; self.args = args; self.port = port; self.udp = udp
    }

    /// The `[Proxy]` line, quoted as the core writes lines (`ProxyDef::to_line`).
    var line: String {
        var parts = ["external", "exec=" + Self.quoted(exec)]
        let args = args.trimmingCharacters(in: .whitespaces)
        if !args.isEmpty { parts.append("args=" + Self.quoted(args)) }
        parts.append("socks-port=\(port)")
        if !udp { parts.append("udp=false") }
        return "\(name.trimmingCharacters(in: .whitespaces)) = " + parts.joined(separator: ", ")
    }

    /// What is wrong with the node as filled in, or nil. The core checks the line again
    /// before the library is saved.
    func problem(fileManager: FileManager = .default) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L("节点名称不能为空") }
        if !exec.hasPrefix("/") { return L("未选择程序（需完整路径）") }
        var directory: ObjCBool = false
        guard fileManager.fileExists(atPath: exec, isDirectory: &directory), !directory.boolValue else { return L("找不到此程序") }
        guard fileManager.isExecutableFile(atPath: exec) else { return L("此文件无法作为程序运行") }
        if [exec, args].contains(where: { $0.contains(where: \.isNewline) }) { return L("程序路径和参数不能包含换行") }
        if !Self.balanced(args) { return L("参数中的引号未成对") }
        guard (1...65535).contains(port) else { return L("SOCKS5 端口须为 1–65535") }
        return nil
    }

    /// The program's file name, for lists.
    var programName: String { URL(fileURLWithPath: exec).lastPathComponent }

    // MARK: text

    /// A value as the core reads it: bare, or a JSON string when it holds a comma, a quote,
    /// a line break or surrounding spaces.
    static func quoted(_ value: String) -> String {
        guard value.contains(where: { ",\"\r\n".contains($0) }) || value.trimmingCharacters(in: .whitespaces) != value else { return value }
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }

    static func unquote(_ value: String) -> String {
        guard value.hasPrefix("\"") else { return value }
        if let decoded = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) { return decoded }
        return String(value.dropFirst().dropLast())
    }

    /// Comma-separated fields; commas inside quotes (with backslash escapes) stay.
    static func fields(_ text: String) -> [String] {
        var out: [String] = [], current = "", quoted = false, escaped = false
        for c in text {
            if escaped { current.append(c); escaped = false; continue }
            if quoted && c == "\\" { current.append(c); escaped = true; continue }
            if c == "\"" { quoted.toggle() }
            if c == ",", !quoted { out.append(current.trimmingCharacters(in: .whitespaces)); current = "" } else { current.append(c) }
        }
        out.append(current.trimmingCharacters(in: .whitespaces))
        return out.filter { !$0.isEmpty }
    }

    /// Quotes in arguments pair up as a shell would read them (`external::split_args`).
    static func balanced(_ args: String) -> Bool {
        var quote: Character?
        var escaped = false
        for c in args {
            if escaped { escaped = false; continue }
            if c == "\\" && quote != "'" { escaped = true; continue }
            if let q = quote { if c == q { quote = nil } } else if c == "\"" || c == "'" { quote = c }
        }
        return quote == nil && !escaped
    }
}

extension Core {
    /// Saves an external node in the node library: new, or `originalName` edited (a new name
    /// reaches every profile through `renameLibraryItem`).
    func saveExternalNode(_ node: ExternalNode, originalName: String?) async -> String? {
        if let problem = node.problem() { return problem }
        let text = nodeLibrary.read()
        let name = node.name.trimmingCharacters(in: .whitespaces)
        if let problem = NodeLibrary.nameProblem(name, library: text, profiles: profileTexts(), except: originalName) { return problem }
        if let originalName {
            var kept = node
            kept.name = originalName
            guard let updated = ConfigText.replace(originalName, in: "Proxy", with: kept.line, of: text) else { return L("节点已被删除，请刷新后重试") }
            if let error = await writeLibrary(updated, expected: text) { return error }
            if name != originalName, let error = await renameLibraryItem(.node(originalName), to: name) { return error }
        } else {
            let base = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NodeLibrary.header : text
            if let error = await writeLibrary(ConfigText.insert(node.line, into: "Proxy", of: base), expected: text) { return error }
        }
        libraryChanged()
        return nil
    }
}

/// 添加节点 → 外部程序, and 编辑 on an external node.
struct ExternalNodeForm: View {
    @Environment(Core.self) var core
    let original: ExternalNode?
    var done: () -> Void
    var cancel: () -> Void
    @State private var node = ExternalNode()
    @State private var portText = "1080"
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("将自定义代理程序用作节点：使用该节点时 Sluice 启动程序，并将该节点的连接转发到程序在本机监听的 SOCKS5 端口；Sluice 退出或节点被删除时结束程序。Sluice 不检查程序的协议与兼容性")
                .font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            SheetField(label: "节点名称", prompt: "例如 我的工具", text: $node.name)
            HStack(alignment: .bottom, spacing: 12) {
                SheetField(label: "程序", prompt: "/usr/local/bin/…", text: $node.exec)
                Button("选择…", action: choose).glassButton()
            }
            SheetField(label: "启动参数（可选）", prompt: "例如 -c \"/Users/me/tool config.json\"", text: $node.args)
            SheetField(label: "SOCKS5 端口（127.0.0.1）", prompt: "1080", text: $portText).frame(width: 220)
            SheetRowGroup {
                SheetSwitchRow(title: "经此程序转发 UDP", detail: "程序的 SOCKS5 不支持 UDP 转发时关闭", isOn: $node.udp)
            }
            if core.networkExtensionUsed {
                // A caution: the verdict colours its symbol, the sentence stays in ink
                // (design-system.md 6.4, attention colours only a reading or a symbol).
                Label {
                    Text("当前通过系统扩展接管网络，系统扩展无法启动程序；外部程序节点需使用辅助程序方式")
                        .foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Verdict.attention.color)
                }
                .font(DS.body)
            }
            SheetFooter(error: error, primary: busy ? L("正在保存…") : original == nil ? L("添加") : L("保存"),
                        enabled: !busy && !node.name.isEmpty && !node.exec.isEmpty, cancelEnabled: !busy, cancel: cancel) {
                node.port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 0
                busy = true
                Task {
                    error = await core.saveExternalNode(node, originalName: original?.name)
                    busy = false
                    if error == nil { done() }
                }
            }
        }
        .disabled(busy)
        .onAppear {
            if let original { node = original; portText = String(original.port) }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.message = L("选择作为节点运行的程序")
        if !node.exec.isEmpty { panel.directoryURL = URL(fileURLWithPath: node.exec).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        node.exec = url.path
        if node.name.isEmpty { node.name = url.lastPathComponent }
    }
}

/// 编辑 for an external node in the library.
struct ExternalNodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let node: ExternalNode
    var saved: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "terminal", title: "编辑外部程序节点", detail: "修改将应用于所有配置")
            ExternalNodeForm(original: node, done: { saved(); dismiss() }, cancel: { dismiss() })
        }
        .fittedSheet(width: 600)
    }
}
