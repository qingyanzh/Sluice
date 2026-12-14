import XCTest
@testable import SluiceApp

final class ConfigurationPagesLocalizationTests: XCTestCase {
    func testEnglishLanguageDecisionRequiresTheAppsEnglishResources() {
        if Localization.isEnglish {
            XCTAssertNotEqual(L("系统代理"), "系统代理", "English metadata from a test host must not make Chinese pages use English-only derived labels")
        }
    }

    func testAnEnglishAppBundleStillUsesItsTranslation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("en.lproj"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "test.sluice.\(UUID().uuidString)", "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: root.appendingPathComponent("Info.plist"))
        try PropertyListSerialization.data(fromPropertyList: ["系统代理": "System Proxy"], format: .xml, options: 0)
            .write(to: root.appendingPathComponent("en.lproj/Localizable.strings"))
        XCTAssertTrue(Localization.usesEnglish(in: try XCTUnwrap(Bundle(url: root))))
    }
    /// English metadata without the app's table (an XCTest host) is not English.
    func testEnglishMetadataWithoutTheTableIsNotEnglish() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("en.lproj"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "test.sluice.\(UUID().uuidString)", "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: root.appendingPathComponent("Info.plist"))
        try PropertyListSerialization.data(fromPropertyList: ["其他": "Other"], format: .xml, options: 0)
            .write(to: root.appendingPathComponent("en.lproj/Localizable.strings"))
        XCTAssertFalse(Localization.usesEnglish(in: try XCTUnwrap(Bundle(url: root))))
    }

    func testEnglishConfigurationPageCopyIsAvailable() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/en.lproj/Localizable.strings")
        let dictionary = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        let keys = [
            "302 重定向",
            "307 重定向",
            "DNS IPv6 查询",
            "DNS 服务器",
            "DNS 规则",
            "DNS 设置",
            "Fake IP 地址段",
            "HTTPS 主机需启用 MITM，且客户端须信任证书",
            "HTTPS 重写和本地映射需启用 MITM、将主机加入解密列表并信任证书。明文 HTTP 无需证书",
            "URL 匹配",
            "URL 正则",
            "URL 重写",
            "https://、h3://、tls:// 或 quic://，多台用逗号分隔",
            "使用默认值",
            "例如 192.0.2.1 或 server:https://1.1.1.1/dns-query",
            "例如 Example (\\w+)",
            "例如 User-Agent",
            "例如 ^https://example\\.com/",
            "例如 example.com 或 *.example.com",
            "最终规则（FINAL）",
            "内容包含无法保存的换行或引号组合，调整后重试",
            "内部改写 URL",
            "出站（可选）",
            "加密 DNS 服务器",
            "加密 DNS 被规则拒绝时可能无法解析。DoQ 仅支持直连，需经代理时使用 DoH 或 DoT",
            "加密 DNS 跟随出站规则",
            "匹配",
            "匹配类型",
            "点按配置名称切换",
            "可填写静态 IP、server: 上游或 script: 脚本引用，按从上到下优先匹配",
            "响应头用 | 分隔，不支持覆盖 Content-Length、Transfer-Encoding 或 Connection",
            "响应头（可选）",
            "响应数据",
            "地址",
            "域名、正则、规则集地址或逻辑条件",
            "填写单行文本、文件路径、地址或 Base64",
            "多台服务器用逗号分隔",
            "头内容",
            "头名称",
            "开启",
            "引导 DNS 服务器",
            "引导失败时回退系统 DNS",
            "拒绝请求",
            "指定代理出站时，DNS 服务器只支持 DoH 或 DoT",
            "操作",
            "操作与内容",
            "支持 $1 等捕获组",
            "支持 $1 等捕获组，可留空",
            "数据类型",
            "文件或地址",
            "普通 DNS 服务器",
            "替换 URL",
            "替换内容",
            "替换已有的头",
            "本地映射",
            "本地映射需要 200–999 状态码，内容和响应头不能包含双引号或换行",
            "检查通过后保存到当前配置，运行中的内核将重新加载",
            "正文匹配（正则）",
            "正文重写",
            "每项设置只能填写一行，多台服务器用逗号分隔",
            "添加一对替换",
            "状态码",
            "留空使用系统 DNS，多台服务器用逗号分隔",
            "留空使用默认值，多台服务器用逗号分隔",
            "留空跟随 DNS 设置，可填 DIRECT、节点或策略组名",
            "移除此对替换",
            "继承 IPv6 设置",
            "缓存",
            "至少需要一对正文匹配和替换内容",
            "要追加或替换的值",
            "规则从上到下匹配，指定代理出站时只支持 DoH（https://）或 DoT（tls://）",
            "解析代理节点和 DNS 服务器的域名",
            "匹配条件和 DNS 服务器不能为空，每个字段仅限一行",
            "URL 正则须为单行",
            "域名和地址不能为空，域名不能包含空白、等号或节标题",
            "文件路径或地址不能为空",
            "HTTP 头名称或值无效",
            "请求头重写",
            "Base64 数据无效",
            "跟随 DNS 设置",
            "追加",
            "选择已有出站",
            "部分行无法以表格显示，已保留原文，需在配置文件中编辑",
            "配置已切换、更新或正在应用，关闭后重新编辑",
            "静态域名与分域解析",
            "默认 198.18.0.0/15",
            "重写",
            "内部改写",
            "替换",
            "HTTPS 解密",
            "仅解密列表中的主机，客户端须信任证书",
            "例如 example.com, *.example.com, -skip.example.com",
            "主机以逗号分隔，前缀 - 表示排除，非 443 端口写作 host:port。列表为空时不解密",
            "主机列表只能填写一行，多台主机用逗号分隔",
        ]
        for key in keys {
            let translation = try XCTUnwrap(dictionary[key], "Missing English copy: \(key)")
            XCTAssertFalse(translation.isEmpty)
            XCTAssertNotEqual(translation, key)
        }
    }

    func testNoGlassSliderStringsRemain() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/en.lproj/Localizable.strings")
        let strings = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(strings.contains("\"玻璃效果\" ="), "the removed glass slider's strings should be gone")
    }
}
