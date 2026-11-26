import Foundation
import SluiceHelperShared

/// Turns raw core, network and system errors into a sentence a user can act on.
/// The raw text stays available as detail; it is never the headline.
struct FriendlyError: Equatable {
    let headline: String
    var hint: String?
    var detail: String?

    static func explain(_ raw: String) -> FriendlyError {
        let lines = raw.split(separator: "\n", maxSplits: 1).map(String.init)
        let first = lines.first ?? raw
        if raw.contains("恢复原网络设置失败") || raw.contains("恢复未完成") {
            return FriendlyError(headline: "网络设置尚未恢复",
                                 hint: "请在系统设置的当前网络服务中检查代理和 DNS，恢复为接管前的设置，仍无法联网时，在日志中查看恢复失败的具体原因",
                                 detail: raw)
        }
        // Match the whole error before accepting an app-written prefix. A reason
        // often follows “启动失败：” on the same line, rather than a new line.
        if let line = Core.errorLine(in: raw) {
            return FriendlyError(headline: "配置第 \(line) 行有误", hint: "在「配置 · 文本」中检查该行及其引用的节点、策略组，保存并校验通过后重试", detail: raw)
        }
        let text = raw.lowercased()
        // A file in Desktop, Documents, Downloads or iCloud Drive: macOS privacy protection, not
        // missing administrator rights, so repairing the Helper would not help.
        if ["permission denied", "operation not permitted"].contains(where: text.contains), let file = ProtectedFolder.file(in: raw) {
            let name = (file.path as NSString).lastPathComponent
            return FriendlyError(headline: String(format: L("macOS 不允许读取「%@」里的文件"), L(file.folder)),
                                 hint: String(format: L("Sluice 内核（增强模式下由辅助程序运行）不能读取「桌面」「文稿」「下载」和 iCloud 云盘里的文件。点「复制到配置文件夹」，Sluice 会把「%@」复制到自己的配置文件夹并改用这份副本"), name),
                                 detail: raw)
        }
        for (patterns, headline, hint) in rules where patterns.contains(where: { text.contains($0) }) {
            return FriendlyError(headline: headline, hint: hint, detail: raw)
        }
        if isReadable(first) {
            return FriendlyError(headline: first, hint: "在「日志」中查看本次操作的错误，按提示检查配置或网络后重试，仍无法解决时，可在设置中导出诊断信息", detail: raw)
        }
        return FriendlyError(headline: "操作没有完成", hint: "请查看下方错误详情，并在「日志」中查看本次操作的第一条错误，仍无法解决时，可在设置中导出诊断信息", detail: raw)
    }

    /// Chinese text without obvious machine tokens reads as already written for people.
    private static func isReadable(_ line: String) -> Bool {
        let hasChinese = line.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        let machine = ["error", "failed", "http ", "os error", "errno", "0x", "::", "{", "panicked"]
        return hasChinese && !machine.contains { line.lowercased().contains($0) }
    }

    private static let rules: [([String], String, String)] = [
        ([SystemProxyPreferencesBusy.reply.lowercased(), "preferences update currently in progress"], "macOS 正在更新网络设置", "请稍等片刻，再切换系统代理或增强模式"),
        (["订阅无法使用"], "订阅已无法使用", "以下订阅已过期或流量用尽，代理可能无法正常工作\n在「订阅」页续费、购买流量或更换订阅，然后点「全部更新」，具体订阅见下方详情"),
        (["using stale cache", "using stale database cache"], "远程资源更新失败，已使用缓存", "当前先使用已下载的订阅或规则，内容可能不是最新\n确认网络可以上网，如该地址需要代理，先启动已有配置，再到「订阅」中重试更新，具体下载失败原因见下方详情"),
        (["no default route", "are you online?"], "网络尚未就绪，增强模式无法启动", "检查 Wi-Fi、网线或热点是否已连接，并用浏览器确认可以上网\n切换网络或唤醒后，等待网络恢复再开启增强模式，仍失败时，到系统网络设置检查是否已获取 IP 地址和路由"),
        (["already used by", "another proxy app's tun"], "增强模式与其他代理的虚拟网卡冲突", "关闭其他代理或 VPN 软件的增强模式，等待其虚拟网卡释放后重试\n如需同时运行多个代理，请让其他代理保持普通模式，只由一个程序开启增强模式"),
        (["config file not found"], "找不到当前配置文件", "在「配置」中重新选择或导入配置，确认文件没有被移动或删除，再启动"),
        (["core binary not found", "找不到 sluice 内核", "couldn't launch the core"], "无法启动 Sluice 内核", "重新安装完整的 Sluice.app，并从「应用程序」文件夹打开\n若系统阻止运行，请在系统设置的「隐私与安全性」中查看提示，仍失败时导出诊断信息"),
        (["缺少 api-listen", "add `api-listen", "没有 http-listen 或 socks5-listen"], "配置缺少必要的监听设置", "在「配置 · 文本」的 [General] 中设置 api-listen，并设置 http-listen 或 socks5-listen，保存并重新启动"),
        (["内核启动超时", "等待内核就绪超时"], "内核未能及时就绪", "在「日志」中查看启动期间的第一条下载、DNS 或监听错误\n确认网络可用，订阅或规则下载超时时，使用已有可用配置启动，再更新远程资源"),
        (["内核停止超时"], "内核未能正常停止", "稍等片刻后重试，若仍无法停止，先关闭系统代理，再退出并重新打开 Sluice\n如网络仍异常，检查系统代理和 DNS 是否恢复，并导出诊断信息"),
        (["tls handshake with download server timed out", "download timed out"], "订阅或规则下载超时", "确认当前网络能够访问下载地址，必要时更换网络\n如该地址需要代理，先启动已有可用配置，再更新订阅或规则，已有缓存时可继续使用缓存"),
        (["address already in use", "addrinuse", "占用"], "端口已被其他程序占用", "查看错误详情中的端口和程序名称，退出占用该端口的程序，或在「配置 · 常规」中更换对应的监听端口，然后重启内核"),
        (["nodename nor servname", "failed to lookup", "resolve download server", "resolve ", "dns lookup"], "无法解析服务器地址", "确认 Wi-Fi、网线或热点已联网，并检查地址拼写\n在系统网络设置中检查 DNS，切换网络后等待连接恢复再试，避免 DNS 指向已退出的代理"),
        (["辅助程序", "helper unavailable", "helper protocol", "xpc", "requiresapproval"], "代理辅助程序尚不可用", "从「应用程序」文件夹运行 Sluice，在设置的「代理辅助程序」中查看状态并修复，按系统提示完成授权\n若提示等待批准，前往系统设置的「通用 → 登录项与扩展」允许 Sluice 后重试"),
        (["http 401", "http 403", "status 401", "status 403", "forbidden"], "订阅服务器拒绝了访问", "订阅链接可能已过期或被重置：在服务商处重新复制订阅地址，到「订阅」中编辑该订阅、替换地址后保存"),
        (["http 404", "status 404"], "订阅地址不存在", "地址可能复制不完整：在服务商处重新复制完整链接，到「订阅」中编辑该订阅并保存"),
        (["http 429", "too many requests"], "请求过于频繁", "订阅服务器暂时限制了访问：等几分钟后，在「订阅」中点「全部更新」重试"),
        (["http 5", "status 5", "bad gateway", "service unavailable"], "订阅服务器暂时不可用", "这是服务商一侧的问题：已下载的节点仍可继续使用，稍后在「订阅」中重试更新"),
        (["connection reset", "connection aborted", "broken pipe", "unexpected eof"], "下载连接被中断", "可先启动已有可用配置，让下载通过当前代理，再重新导入或更新订阅"),
        (["timed out", "timeout", "deadline"], "连接超时", "检查网络是否可用，如订阅需要代理才能访问，可先开启系统代理再更新"),
        (["certificate", "tls", "ssl", "handshake"], "安全连接失败", "服务器证书无效，或当前网络拦截了连接：确认地址以 https:// 开头且拼写正确，在公共网络中可更换网络后重试"),
        (["dns", "lookup", "resolve", "nodename nor servname"], "无法解析服务器地址", "确认已联网，并检查地址中的域名拼写，切换网络后等待连接恢复再试"),
        (["connection refused", "connect error", "network is unreachable", "no route"], "无法连接到服务器", "确认已联网，如该服务需要代理才能访问，先开启系统代理再重试"),
        (["permission denied", "operation not permitted"], "没有足够的权限", "查看下方详情中被拒绝的文件或操作。开启增强模式时出现，在「设置 › 网络接管 › 代理辅助程序」中点「修复辅助程序」，按系统提示完成授权；读取订阅文件时出现，在「节点」页重新添加这个文件，Sluice 会把它复制到自己的配置文件夹"),
        (["unknown subscription"], "策略组引用了不存在的订阅", "在「策略」页编辑该组，移除已删除的订阅后保存"),
        (["unknown policy", "unknown proxy", "refers to", "no such group"], "引用了不存在的节点或策略组", "在「策略」或「规则」页把它替换为现有的节点或策略组，保存后重试"),
        (["regex", "regular expression"], "过滤规则不是有效的正则表达式", "把节点过滤改成有效的正则，例如：香港|HK|日本，留空表示不过滤"),
        (["no such file", "not exist"], "找不到文件", "文件可能已被移动或删除：在「配置」中重新选择或导入该文件"),
        (["restart required", "listen or enhanced-mode"], "需要重启内核才能生效", "修改了监听端口或增强模式：在「活动」页点「重载配置」，或关闭后重新开启系统代理"),
        (["no proxies", "no nodes", "empty"], "没有可用节点", "订阅内容为空，或节点过滤条件过严：放宽或清空该订阅的节点过滤后，在「订阅」中重新更新"),
    ]
}
