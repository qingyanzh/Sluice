import Foundation
import SluiceHelperShared
import SluiceMenuKit

/// Every kind of notice. The core's codes (`resources/problem-codes.txt`) come first; the
/// rest are the app's own. Each has exactly one place in `NoticeCatalog` that words it.
enum NoticeCode: String, CaseIterable {
    // The core's (src/problem.rs).
    case fetchNoNodes = "fetch.no_nodes", fetchTimeout = "fetch.timeout", fetchDns = "fetch.dns"
    case fetchUnreachable = "fetch.unreachable", fetchTls = "fetch.tls", fetchDenied = "fetch.denied"
    case fetchNotFound = "fetch.not_found", fetchRateLimited = "fetch.rate_limited", fetchServerError = "fetch.server_error"
    case fetchInvalid = "fetch.invalid", fileProtected = "file.protected", fileMissing = "file.missing"
    case subscriptionDepleted = "subscription.depleted", subscriptionExpired = "subscription.expired"
    case groupEmpty = "group.empty", scopeMissing = "scope.missing", moduleFailed = "module.failed"
    case configLine = "config.line", configMissing = "config.missing", configListenMissing = "config.listen_missing"
    case configUnknownPolicy = "config.unknown_policy"
    case listenInUse = "listen.in_use", ruleNoDatabase = "rule.no_database", ruleOptionIgnored = "rule.option_ignored"
    case hostLineIgnored = "host.line_ignored"
    case dnsServerRefused = "dns.server_refused"
    case networkNotReady = "network.not_ready", tunNoDefaultRoute = "tun.no_default_route"
    case tunConflict = "tun.conflict", tunInterfaceGone = "tun.interface_gone"
    case vpnPresent = "vpn.present", fakeIpMemoryOnly = "fakeip.memory_only", gatewayNeedsHelper = "gateway.needs_helper"
    case networkProtectionFailed = "network.protection_failed"
    case networkRestoreFailed = "network.restore_failed", failed = "failed"

    // The app's own.
    case actionFailed = "app.action_failed"
    case coreMissing = "app.core_missing", coreStartTimeout = "app.core_start_timeout", coreStopTimeout = "app.core_stop_timeout"
    case coreStarted = "app.core_started", coreStopped = "app.core_stopped", coreExited = "app.core_exited", coreAttached = "app.core_attached"
    case proxyListening = "app.proxy_listening", networkChanged = "app.network_changed", systemBusy = "app.system_busy"
    case tunnelDisconnected = "app.tunnel_disconnected", recoveryRetrying = "app.recovery_retrying"
    case helperNeeded = "app.helper_needed", helperRepairFailed = "app.helper_repair_failed"
    case proxyReclaimed = "app.proxy_reclaimed", proxyReclaimFailed = "app.proxy_reclaim_failed", routesTaken = "app.routes_taken"
    case networkOffline = "app.network_offline", networkRestored = "app.network_restored"
    case subscriptionUpdated = "app.subscription_updated", fileCopied = "app.file_copied"
    case templateRenamed = "app.template_renamed", templateRenameFailed = "app.template_rename_failed"
    case mitmNeedsCertificate = "app.mitm_needs_certificate"
    case ruleExists = "app.rule_exists", regionsRechecked = "app.regions_rechecked"
    case scriptUpdated = "app.script_updated", scriptNotification = "app.script_notification"
    case guardPresetsUpdated = "app.guard_presets_updated", guardAppsAdded = "app.guard_apps_added"
    case guardViolation = "app.guard_violation", guardLeak = "app.guard_leak", guardSuspect = "app.guard_suspect"
    case guardSuspectConfirmed = "app.guard_suspect_confirmed"
    case guardExitFamily = "app.guard_exit_family", guardExitBlocked = "app.guard_exit_blocked", guardExitRestored = "app.guard_exit_restored"
    case guardLockdown = "app.guard_lockdown", killSwitchConflict = "app.kill_switch_conflict"
    case killSwitchFailed = "app.kill_switch_failed", killSwitchHeld = "app.kill_switch_held"
    case killSwitchOn = "app.kill_switch_on", killSwitchOff = "app.kill_switch_off"
    case licenseStale = "app.license_stale", licenseExpired = "app.license_expired", licenseSignIn = "app.license_sign_in"
    case updateAvailable = "app.update_available", updateReady = "app.update_ready", updateInstalled = "app.update_installed"
    case updateCheckFailed = "app.update_check_failed", crashReported = "app.crash_reported"
    case claudeFolderKept = "app.claude_folder_kept", claudeRestoreFailed = "app.claude_restore_failed"
    case claudeSwitchFailed = "app.claude_switch_failed", claudeQuota = "app.claude_quota", codexQuota = "app.codex_quota"
    case claudeSessionsShareFailed = "app.claude_sessions_share_failed"
    case claudeSessionsSetAside = "app.claude_sessions_set_aside", claudeSessionsUnsaved = "app.claude_sessions_unsaved"

    /// The codes the core reports; must equal `resources/problem-codes.txt`.
    static var core: [NoticeCode] { allCases.filter { !$0.rawValue.hasPrefix("app.") } }
}

/// The one place notice text is written. Rules:
/// the title is the subject and its outcome, at most 20 characters besides names, no full
/// stop and no 请; the reason is one sentence, what was done first and then why, at most 40
/// characters; the action is a 2–4 character verb; the raw error is only a detail field.
enum NoticeCatalog {
    /// Whether a notice may light the bell, decided with the notice's wording: warnings and errors that still need a person, an update to
    /// install, a script's own notification. Records go in the list quietly, among them warnings
    /// that report what already happened or fixed itself (the proxy reclaimed, a background update
    /// check, apps added to a guard, a connection the guard refused).
    static func interrupts(_ notice: AppNotice) -> Bool {
        switch notice.level {
        case .status: return false
        case .info: return [.updateAvailable, .updateReady, .scriptNotification].contains(notice.code)
        case .warning, .error, .critical:
            return ![.proxyReclaimed, .updateCheckFailed, .guardAppsAdded, .guardViolation].contains(notice.code)
        }
    }

    // MARK: the core's problems

    static func notice(for problem: CoreProblem) -> AppNotice {
        let code = NoticeCode(rawValue: problem.code) ?? .failed
        let name = problem.subject?.name ?? ""
        let thing = subjectPhrase(problem.subject)
        let kept = cachePhrase(problem.cacheAt)
        // A download that names no subject (a profile's check) still says what failed:
        // never a sentence that starts with “的”. Only downloads; other codes word their own.
        let fetched = thing.isEmpty ? L("所需的远程文件") : thing
        var fields: [AppNotice.Field] = []
        if let subject = problem.subject, subject.kind != "group" { fields.append(.init(label: L("对象"), value: thing)) }
        if let status = problem.status { fields.append(.init(label: L("HTTP 状态"), value: "\(status)")) }
        if let at = problem.cacheAt, at > 0 { fields.append(.init(label: L("缓存"), value: dateText(at))) }
        var notice = AppNotice(code: code, subject: problem.subject.map { "\($0.kind)=\($0.name)" }, level: .error, title: "", fields: fields, raw: problem.raw)
        let fetchLevel: AppEventLevel = (problem.cacheAt ?? 0) > 0 ? .warning : .error
        let fix: NoticeAction? = problem.subject.flatMap { subject in
            switch subject.kind {
            case "subscription": .editSubscription(subject.name)
            case "rule_set", "database": .showRuleSets
            case "module": .showModules
            case "template": .updateSubscriptions
            default: nil
            }
        }
        let retry: NoticeAction? = problem.subject?.kind == "rule_set" || problem.subject?.kind == "database" ? .showRuleSets : .updateSubscriptions
        switch code {
        case .fetchNoNodes:
            notice.set(fetchLevel, L("\(fetched)未返回可用节点"), L("\(kept)，订阅链接可能已失效"), fix)
        case .fetchTimeout:
            notice.set(fetchLevel, L("\(fetched)更新超时"), L("\(kept)，服务器未及时响应"), retry)
        case .fetchDns:
            notice.set(fetchLevel, L("\(fetched)的域名无法解析"), L("\(kept)，检查网络或地址拼写"), retry)
        case .fetchUnreachable:
            notice.set(fetchLevel, L("\(fetched)的服务器无法连接"), L("\(kept)，连接被拒绝或中断"), retry)
        case .fetchTls:
            notice.set(fetchLevel, L("\(fetched)的安全连接失败"), L("\(kept)，证书无效或连接被拦截"), retry)
        case .fetchDenied:
            notice.set(fetchLevel, L("\(fetched)被服务器拒绝（HTTP \(problem.status ?? 403)）"), L("\(kept)，链接可能已过期或被重置"), fix)
        case .fetchNotFound:
            notice.set(fetchLevel, L("\(fetched)的地址不存在（HTTP \(problem.status ?? 404)）"), L("\(kept)，链接可能复制不完整"), fix)
        case .fetchRateLimited:
            notice.set(fetchLevel, L("\(fetched)更新过于频繁（HTTP 429）"), L("\(kept)，服务器暂时限制访问"), nil)
        case .fetchServerError:
            notice.set(fetchLevel, L("\(fetched)的服务器异常（HTTP \(problem.status ?? 500)）"), L("\(kept)，服务商侧故障"), retry)
        case .fetchInvalid:
            notice.set(fetchLevel, L("\(fetched)的内容无法解析"), L("\(kept)，格式不受支持或内容已损坏"), fix)
        case .fileProtected:
            let folder = problem.other.map(folderName) ?? L("受保护的文件夹")
            notice.set(.error, L("macOS 阻止读取\(thing)"), L("文件位于受隐私保护的「\(folder)」"),
                       problem.subject?.kind == "subscription" ? .copyFileIntoSluice(name) : nil)
        case .fileMissing:
            // Without a subject the file is named from the core's text; the HTTPS decryption
            // certificate is its own case (a module with [MITM] read as a moved file).
            let file = problem.raw.flatMap(Self.fileName(in:))
            if let file, file.hasSuffix(".crt") || file.hasSuffix(".p12") || file.hasSuffix(".key") {
                notice.set(.error, L("HTTPS 解密证书尚未生成"), String(format: L("在“%@”中生成证书后再试"), L(Pane.rewrite.title)), nil)
            } else if thing.isEmpty {
                notice.set(.error, file.map { String(format: L("找不到文件 %@"), $0) } ?? L("找不到所需的文件"), L("文件已被移动或删除"), fix)
            } else {
                notice.set(.error, L("找不到\(thing)的文件"), L("文件已被移动或删除"), fix)
            }
        // The health's own words (`SubscriptionHealth`: 流量已用完, 已过期), as every page says them.
        case .subscriptionDepleted:
            notice.set(.warning, L("订阅「\(name)」流量已用完"), L("其节点可能无法连接"), .showSubscriptions)
        case .subscriptionExpired:
            notice.set(.warning, L("订阅「\(name)」已过期"), L("其节点可能无法连接"), .showSubscriptions)
        case .groupEmpty:
            // A problem, as the policy page judges the same group (`PolicyGroupFacts.problem`):
            // its connections are refused (red there, amber here).
            notice.set(.error, L("策略组「\(name)」无可用节点"), L("经该组的连接将被拒绝"), .editGroup(name))
        case .scopeMissing:
            notice.set(.warning, L("节点范围中 \(problem.count ?? 0) 个节点已不存在"), L("已从订阅中移除，不再参与分流"), .editNodeScope)
        case .moduleFailed:
            notice.set(.warning, L("模块「\(name)」未生效"), L("模块内容未合并到配置"), .showModules)
        case .configLine:
            notice.set(.error, L("配置第 \(problem.line ?? 0) 行有误"), CoreReason.text(problem.raw) ?? L("内核未载入此配置"), .openProfile)
        case .configUnknownPolicy:
            // Which group or rule, and the name it gives that the profile does not have.
            let missing = problem.other ?? "?"
            switch problem.subject?.kind {
            case "group":
                notice.set(.error, L("策略组「\(name)」引用了不存在的策略「\(missing)」"), L("内核未载入此配置"), .editGroup(name))
            case "dns_rule":
                notice.set(.error, L("DNS 规则引用了不存在的策略「\(missing)」"), L("内核未载入此配置"), .openProfile)
            default:
                notice.set(.error, L("规则引用了不存在的策略「\(missing)」"), L("内核未载入此配置"), .openProfile)
            }
        case .configMissing:
            notice.set(.error, L("找不到当前配置文件"), L("文件已被移动或删除"), .chooseProfile)
        case .configListenMissing:
            notice.set(.error, L("配置缺少监听设置"), L("需要 http-listen、socks5-listen 或增强模式"), .openProfile)
        case .listenInUse:
            notice.set(.error, problem.port.map { L("端口 \($0) 已被占用") } ?? L("监听端口已被占用"), L("另一程序正在使用该端口"), .showProxyService)
        case .ruleNoDatabase:
            notice.set(.warning, L("\(name) 规则缺少数据库"), L("这些规则将无法命中"), .openProfile)
        case .ruleOptionIgnored:
            notice.set(.warning, String(format: L("%lld 条规则的选项不受支持"), problem.count ?? 1),
                       String(format: L("规则照常匹配，已忽略 %@"), problem.other ?? "?"), .showRules)
        case .hostLineIgnored:
            notice.set(.warning, String(format: L("%lld 条 [Host] 记录未生效"), problem.count ?? 1), L("\(name) 不是主机名"), .openProfile)
        case .dnsServerRefused:
            notice.set(.warning, L("DNS 服务器 \(name) 被规则拒绝"), L("该服务器负责的域名无法解析"), .showRules)
        case .networkNotReady where problem.subject != nil:
            // A download the network kept from running (`netstate`): it is retried once the
            // network works; only an update the user asked for, or one with nothing cached, says so.
            notice.set(.warning, L("\(thing)待联网后更新"), L("\(kept)，当前网络未就绪"), nil)
        case .networkNotReady, .tunNoDefaultRoute:
            notice.set(.error, L("网络未就绪，增强模式未启动"), L("系统没有默认路由"), nil)
        case .tunConflict:
            notice.set(.error, L("增强模式与其他虚拟网卡冲突"), L("\(problem.other ?? L("另一网卡"))占用了相同地址"), .useSystemProxy)
        case .tunInterfaceGone:
            notice.set(.info, L("增强模式绑定的网卡已断开"), L("正在按新网络重启增强模式"), nil)
        case .vpnPresent:
            notice.set(.info, L("检测到其他 VPN：\(name)"), L("Sluice 自身的连接经物理网卡绕过该 VPN"), nil)
        case .fakeIpMemoryOnly:
            notice.set(.warning, L("虚拟地址表仅保存在内存"), L("内核重启后已分配的虚拟地址失效"), nil)
        case .gatewayNeedsHelper:
            notice.set(.warning, L("网关模式需要辅助程序后端"), L("系统扩展无法开启 IP 转发"), .showProxyService)
        case .networkProtectionFailed:
            notice.set(.critical, L("网络保护自检未通过"), L("内核正在重试修复，详情见诊断"), .showLogs)
        case .networkRestoreFailed:
            notice.set(.critical, L("网络设置尚未恢复"), L("系统代理或 DNS 仍指向 Sluice，已保留备份"), .showLogs)
        default:
            notice.set(.error, L("操作未完成"), nil, .showLogs)
        }
        return notice
    }

    /// “订阅「测试」”, “规则集「广告」”: what a problem is about, as people call it.
    /// The last file name a core message mentions (“…/ca.crt: No such file”), if any.
    static func fileName(in text: String) -> String? {
        let pattern = #"[A-Za-z0-9_.\-]+\.[A-Za-z0-9]{2,8}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.last.flatMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    static func subjectPhrase(_ subject: CoreProblem.Subject?) -> String {
        guard let subject else { return "" }
        let short = { (source: String) -> String in
            guard source.contains("/") else { return source }
            return URL(string: source)?.lastPathComponent.removingPercentEncoding ?? (source as NSString).lastPathComponent
        }
        switch subject.kind {
        case "subscription": return L("订阅「\(subject.name)」")
        case "template": return L("模板「\(subject.name)」")
        case "rule_set": return L("规则集「\(short(subject.name))」")
        case "database": return L("数据库「\(short(subject.name))」")
        case "module": return L("模块「\(subject.name)」")
        case "group": return L("策略组「\(subject.name)」")
        case "rule": return L("规则「\(subject.name)」")
        case "dns_rule": return L("DNS 规则「\(subject.name)」")
        default: return "「\(short(subject.name))」"
        }
    }

    /// What stands in for a failed download: today's copy by its time, an older one by its day,
    /// both as `DisplayFormat` writes them in the interface language.
    static func cachePhrase(_ at: Int?, now: Date = Date()) -> String {
        // 0 is “not known”, never 1970 (as `AppEvents.sync` reads the core's times).
        guard let at, at > 0 else { return L("暂无可用副本") }
        let date = Date(timeIntervalSince1970: TimeInterval(at))
        let day = DisplayFormat.date(date, now: now)
        // The same day as now, on DisplayFormat's own calendar: a moment today is its time alone.
        if day == DisplayFormat.date(now, now: now) { return L("已沿用今天 \(DisplayFormat.moment(date, now: now)) 的缓存") }
        return L("已沿用\(day)的缓存")
    }

    private static func dateText(_ at: Int) -> String {
        DisplayFormat.dateTime(Date(timeIntervalSince1970: TimeInterval(at)))
    }

    private static func folderName(_ folder: String) -> String {
        switch folder {
        case "Desktop": L("桌面")
        case "Documents": L("文稿")
        case "Downloads": L("下载")
        default: L("iCloud 云盘")
        }
    }

    // MARK: failed actions

    /// An action the person started did not complete. A core error carrying a problem is
    /// worded by its code, under the action's name; anything else keeps its own words.
    static func actionFailed(_ action: String, _ error: Error) -> AppNotice {
        if error is SystemProxyPreferencesBusy { return systemBusy }
        return actionFailed(action, problem: (error as? APIError)?.problem, raw: error.localizedDescription)
    }

    static func actionFailed(_ action: String, problem: CoreProblem? = nil, raw: String?) -> AppNotice {
        let title = L("\(action)未完成")
        if let problem, problem.code != NoticeCode.failed.rawValue {
            var notice = notice(for: problem)
            notice.reason = [notice.title, notice.reason].compactMap { $0 }.joined(separator: L("，"))
            notice.title = title
            notice.raw = raw ?? problem.raw
            return notice
        }
        // The app's own messages are already worded for people: the first line is the reason.
        let lines = (raw ?? "").split(separator: "\n", maxSplits: 1).map(String.init)
        let readable = lines.first.map(isReadable) ?? false
        if !readable, let reason = CoreReason.words(problem?.raw ?? raw) {
            return AppNotice(code: .actionFailed, subject: action, level: .error, title: title, reason: reason, action: .showLogs, raw: raw ?? problem?.raw)
        }
        return AppNotice(code: .actionFailed, subject: action, level: .error, title: title,
                      reason: readable ? raw.map(sentence) : raw.flatMap { CoreProblem.said(in: $0) }.map(why), action: readable ? nil : .showLogs,
                      raw: readable ? lines.dropFirst().first : raw)
    }

    /// A failure's text for people: without the core's machine line (`@problem {…}`), which the app
    /// reads, wherever in the text a message quoted it.
    static func peopleLines(_ raw: String) -> String {
        guard raw.contains(CoreProblem.fatalPrefix) else { return raw }
        return raw.split(separator: "\n").compactMap { line -> String? in
            guard let machine = line.range(of: CoreProblem.fatalPrefix) else { return String(line) }
            let before = line[..<machine.lowerBound].trimmingCharacters(in: .whitespaces)
            return before.isEmpty ? nil : before
        }.joined(separator: "\n")
    }

    /// Why the core refused something, in one phrase; what it is about is said by the caller.
    static func why(_ problem: CoreProblem) -> String {
        cause(problem) ?? (problem.code == NoticeCode.failed.rawValue ? CoreReason.text(problem.raw) : nil) ?? notice(for: problem).title
    }

    /// A form's failure in one line: what the app says of it and, when the core classified it, why
    /// (“配置检查未通过，未保存 · 安全连接失败”). The guard page showed the core's whole output.
    static func sentence(_ raw: String) -> String {
        guard let first = raw.split(separator: "\n").first.map(String.init), isReadable(first) else { return shortReason(raw) }
        let cause = CoreProblem.said(in: raw).map(why)
        return ([L(first)] + (cause.map { [$0] } ?? [])).joined(separator: " · ")
    }

    /// A raw failure in one short sentence for a row or an inspector: the catalogue's sentence
    /// when it knows the error, else the raw text's first readable line without markup (an
    /// HTML error page at times), never the bare “操作未完成”.
    static func shortReason(_ raw: String) -> String {
        // A classified failure by its cause alone: the caller names the object.
        if let cause = CoreProblem.said(in: raw).flatMap(Self.cause) { return cause }
        let known = explain(raw)
        if known.code != .failed { return known.title }
        if let words = CoreReason.words(raw) { return words }
        // A download's usual failures, worded as the catalogue words them (a module's
        // refused connection showed the whole raw chain).
        let lower = raw.lowercased()
        let patterns: [(String, String)] = [
            ("connection refused", L("服务器拒绝连接")), ("connect download", L("无法连接服务器")),
            ("timed out", L("连接超时")), ("timeout", L("连接超时")),
            ("dns", L("无法解析服务器地址")), ("failed to lookup", L("无法解析服务器地址")),
            ("certificate", L("安全连接失败")), ("tls", L("安全连接失败")),
            ("404", L("地址不存在（HTTP 404）")), ("403", L("服务器拒绝访问（HTTP 403）")),
        ]
        if let match = patterns.first(where: { lower.contains($0.0) }) { return match.1 }
        let plain = raw.replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? raw
        let line = plain.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return line.count > 120 ? String(line.prefix(119)) + "…" : line
    }

    /// A download's or file's failure as its cause, without the object it happened to (“连接超时”,
    /// “地址不存在（HTTP 404）”): for a line that already names the object. Nil for other codes.
    static func cause(_ problem: CoreProblem) -> String? {
        switch NoticeCode(rawValue: problem.code) ?? .failed {
        case .fetchNoNodes: L("未返回可用节点")
        case .fetchTimeout: L("连接超时")
        case .fetchDns: L("无法解析服务器地址")
        case .fetchUnreachable: L("无法连接服务器")
        case .fetchTls: L("安全连接失败")
        case .fetchDenied: String(format: L("服务器拒绝访问（HTTP %lld）"), problem.status ?? 403)
        case .fetchNotFound: String(format: L("地址不存在（HTTP %lld）"), problem.status ?? 404)
        case .fetchRateLimited: L("更新过于频繁（HTTP 429）")
        case .fetchServerError: String(format: L("服务器异常（HTTP %lld）"), problem.status ?? 500)
        case .fetchInvalid: L("内容无法解析")
        case .fileProtected: L("文件位于受隐私保护的文件夹")
        case .fileMissing: L("文件已被移动或删除")
        case .configLine: CoreReason.text(problem.raw)
        case .failed: CoreReason.words(problem.raw)
        default: nil
        }
    }

    /// Words for an error that comes only as text (an older status field, a form's check):
    /// a `@problem` line in it is worded by its code; text the app wrote for people keeps its
    /// first line; anything else is “操作未完成” with the text as the raw detail.
    static func explain(_ raw: String) -> AppNotice {
        let lines = raw.split(separator: "\n").map(String.init)
        if let problem = lines.lazy.compactMap(CoreProblem.fatal(fromLine:)).first {
            var notice = notice(for: problem)
            let rest = lines.filter { !$0.hasPrefix(CoreProblem.fatalPrefix) }
            notice.raw = rest.joined(separator: "\n")
            // A failure the core has no code for: what the app was doing, then the core's own words.
            // They name the value it refused; folded away, a mistyped setting said only that
            // something had failed.
            if notice.code == .failed {
                if let first = rest.first, isReadable(first) {
                    notice.title = first
                    notice.raw = rest.dropFirst().joined(separator: "\n")
                }
                notice.reason = CoreReason.text(problem.raw)
            }
            return notice
        }
        if let first = lines.first, isReadable(first) {
            return AppNotice(code: .actionFailed, level: .error, title: first, raw: lines.count > 1 ? lines.dropFirst().joined(separator: "\n") : nil)
        }
        return AppNotice(code: .failed, level: .error, title: L("操作未完成"), reason: CoreReason.words(raw), raw: raw)
    }

    /// A failed run of the core's command line: its `@problem` line words it, the other
    /// lines are the raw detail.
    static func actionFailed(_ action: String, coreOutput output: String) -> AppNotice {
        let lines = output.split(separator: "\n").map(String.init)
        let problem = lines.lazy.compactMap(CoreProblem.fatal(fromLine:)).first
        let rest = lines.filter { !$0.hasPrefix(CoreProblem.fatalPrefix) }.joined(separator: "\n")
        return actionFailed(action, problem: problem, raw: rest.isEmpty ? nil : rest)
    }

    /// Chinese words without machine tokens: written for people already.
    static func isReadable(_ line: String) -> Bool {
        let chinese = line.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        let machine = ["error", "failed", "http ", "os error", "errno", "0x", "::", "{", "panicked"]
        return chinese && !machine.contains { line.lowercased().contains($0) }
    }

    // MARK: the core process

    static let apiListenMissing = AppNotice(code: .configListenMissing, subject: "api", level: .error, title: L("配置缺少控制接口"),
                                         reason: L("需要 api-listen，应用通过该接口控制内核"), action: .openProfile)
    static let coreMissing = AppNotice(code: .coreMissing, level: .error, title: L("找不到 Sluice 内核"), reason: L("应用包不完整，重新安装 Sluice"))
    static func coreStartTimeout(raw: String?) -> AppNotice {
        AppNotice(code: .coreStartTimeout, level: .error, title: L("内核未能及时就绪"), reason: L("启动步骤超时"), action: .showLogs, raw: raw)
    }
    static let coreStopTimeout = AppNotice(code: .coreStopTimeout, level: .error, title: L("内核未能正常停止"), reason: L("新配置未应用"), action: .showLogs)
    static let coreStarted = AppNotice(code: .coreStarted, level: .status, title: L("代理内核已启动"))
    static let coreStartedPrivileged = AppNotice(code: .coreStarted, level: .status, title: L("增强模式内核已启动"))
    static let coreStopped = AppNotice(code: .coreStopped, level: .status, title: L("代理内核已停止"))
    static func coreExited(status: Int32?) -> AppNotice {
        AppNotice(code: .coreExited, level: .error, title: L("代理内核意外退出"), reason: status.map { L("退出码 \($0)") }, action: .showLogs)
    }
    static let coreAttached = AppNotice(code: .coreAttached, level: .status, title: L("已连接到正在运行的内核"))
    static func proxyListening(http: String?, socks: String?) -> AppNotice {
        let port = { (address: String) in address.split(separator: ":").last.map(String.init) ?? address }
        let parts = [http.map { "HTTP \(port($0))" }, socks.map { "SOCKS5 \(port($0))" }].compactMap { $0 }
        return AppNotice(code: .proxyListening, level: .status, title: L("代理服务已启动"),
                         reason: parts.isEmpty ? nil : L("端口 ") + parts.joined(separator: " · "),
                         fields: [http.map { .init(label: "HTTP", value: $0) }, socks.map { .init(label: "SOCKS5", value: $0) }].compactMap { $0 })
    }
    static func networkChanged(_ outcome: NetworkChange) -> AppNotice {
        let title: String = switch outcome {
        case .sameInterface: L("网络已变化，增强模式已切换网关")
        case .otherInterface: L("网络已切换，正在重启增强模式")
        case .restartingCore: L("网络已变化，正在重新启动 Sluice")
        case .recheckingGuard: L("网络已变化，正在复查守护出口")
        }
        return AppNotice(code: .networkChanged, subject: "\(outcome)", level: .status, title: title)
    }
    enum NetworkChange { case sameInterface, otherInterface, restartingCore, recheckingGuard }

    static func recoveryRetrying(after seconds: Int, raw: String) -> AppNotice {
        AppNotice(code: .recoveryRetrying, level: .warning, title: L("代理未能自动恢复"), reason: L("\(seconds) 秒后重试"), raw: raw)
    }

    static let systemBusy = AppNotice(code: .systemBusy, level: .warning, title: L("macOS 正在更新网络设置"), reason: L("稍后重新切换系统代理或增强模式"))
    static let tunnelDisconnected = AppNotice(code: .tunnelDisconnected, level: .error, title: L("系统隧道已在 Sluice 之外断开"),
                                           reason: L("可能在系统设置中被关闭，或被其他 VPN 取代"))

    // MARK: helper

    static func helperNeeded(title: String, reason: String, raw: String?) -> AppNotice {
        AppNotice(code: .helperNeeded, level: .warning, title: title, reason: reason, raw: raw)
    }
    static func helperRepairFailed(raw: String) -> AppNotice {
        AppNotice(code: .helperRepairFailed, level: .error, title: L("代理辅助程序修复失败"), reason: L("可在「设置 › 代理辅助程序」中重试"), raw: raw)
    }

    // MARK: system proxy and routes

    static func proxyReclaimed(by name: String, repeated: Bool) -> AppNotice {
        repeated
            ? AppNotice(code: .proxyReclaimed, level: .warning, title: L("\(name) 反复修改系统代理"), reason: L("Sluice 持续恢复，两者同时运行将冲突"))
            : AppNotice(code: .proxyReclaimed, level: .warning, title: L("系统代理被 \(name) 修改，已恢复"), reason: L("流量继续经过 Sluice"))
    }
    static func proxyReclaimFailed(by name: String, raw: String) -> AppNotice {
        AppNotice(code: .proxyReclaimFailed, level: .critical, title: L("系统代理被 \(name) 修改，未能恢复"),
               reason: L("读取系统代理的应用将经 \(name) 联网"), raw: raw)
    }
    static func routesTaken(title: String, reason: String?, critical: Bool) -> AppNotice {
        AppNotice(code: .routesTaken, level: critical ? .critical : .warning, title: title, reason: reason)
    }

    // MARK: connectivity

    /// The network itself is down (layers 1–3): the verdict's conclusion and its basis, in the
    /// words of `NetworkVerdictPresentation`; the guard's consequence as a field.
    static func networkOffline(_ verdict: NetworkVerdictPresentation) -> AppNotice {
        AppNotice(code: .networkOffline, subject: "connectivity", level: .warning, title: verdict.title, reason: verdict.basis,
                  fields: [.init(label: L("出口守护"), value: L("未验证的连接继续暂停"))])
    }
    static func networkRestored(rechecking: Bool) -> AppNotice {
        AppNotice(code: .networkRestored, subject: "connectivity", level: .info, title: L("网络已恢复"), reason: rechecking ? L("正在重新验证守护出口") : nil)
    }

    // MARK: profiles and subscriptions

    static func subscriptionUpdated(_ name: String, summary: String, leftOut: Bool) -> AppNotice {
        AppNotice(code: .subscriptionUpdated, subject: name, level: .info, title: L("订阅「\(name)」已更新"),
               reason: leftOut ? L("新节点不在当前配置的节点范围内") : nil, action: leftOut ? .editNodeScope : nil,
               fields: [.init(label: L("变化"), value: summary)])
    }
    static func fileCopied(_ file: String, subscription: String) -> AppNotice {
        AppNotice(code: .fileCopied, subject: file, level: .info, title: L("已将「\(file)」复制到配置文件夹"), reason: L("订阅「\(subscription)」已改用此副本"))
    }
    static func templateRenamed(_ names: String) -> AppNotice {
        AppNotice(code: .templateRenamed, level: .info, title: L("本地修改的策略组已随模板重命名"), reason: names)
    }
    static func templateRenameFailed(_ names: String, raw: String) -> AppNotice {
        AppNotice(code: .templateRenameFailed, level: .warning, title: L("本地修改的策略组未随模板重命名"), reason: names, action: .openProfile, raw: raw)
    }
    static func ruleExists(_ rule: String, policy: String) -> AppNotice {
        AppNotice(code: .ruleExists, subject: rule, level: .info, title: L("此规则已存在"), reason: "\(rule) → \(policy)", action: .showRules)
    }
    static func mitmNeedsCertificate(_ host: String) -> AppNotice {
        AppNotice(code: .mitmNeedsCertificate, subject: host, level: .warning, title: L("已将 \(host) 加入解密列表"),
                  reason: L("生成并信任解密证书后生效"))
    }
    static func regionsRechecked(_ summary: String) -> AppNotice {
        AppNotice(code: .regionsRechecked, level: .info, title: L("已自动复查出口地区"), fields: [.init(label: L("结果"), value: summary)])
    }
    static func scriptUpdated(_ name: String) -> AppNotice {
        AppNotice(code: .scriptUpdated, subject: name, level: .info, title: L("脚本「\(name)」内容已更新"))
    }
    /// A script's own notification: its words are the script author's.
    static func scriptNotification(id: String, title: String, subtitle: String?, body: String?) -> AppNotice {
        AppNotice(code: .scriptNotification, subject: id, level: .info, title: title, reason: subtitle,
               fields: body.map { [.init(label: L("内容"), value: $0)] } ?? [])
    }

    // MARK: egress guard

    static func guardPresetsUpdated(_ changes: [String]) -> AppNotice {
        AppNotice(code: .guardPresetsUpdated, level: .info, title: L("出口守护清单已更新"), reason: changes.joined(separator: " · "))
    }
    static func guardAppsAdded(_ names: [String]) -> AppNotice {
        AppNotice(code: .guardAppsAdded, level: .warning, title: L("出口守护已加入未守护的应用"), reason: names.joined(separator: " · "), action: .showEgressGuard)
    }
    static func guardViolation(guard name: String, target: String, kind: String) -> AppNotice {
        AppNotice(code: .guardViolation, subject: name, level: .warning, title: L("已断开不符合「\(name)」守护的连接"), reason: "\(target) · \(kind)")
    }
    static func guardLeak(app: String, guard name: String, remote: String, enhanced: Bool, key: String) -> AppNotice {
        AppNotice(code: .guardLeak, subject: key, level: .error, title: L("\(app) 未经 Sluice 连接「\(name)」"),
               reason: enhanced ? L("\(remote) 已绕过隧道，断网保护可阻止") : L("\(remote) 不经系统代理，需开启增强模式"))
    }
    static func guardSuspect(app: String, guard name: String, key: String) -> AppNotice {
        AppNotice(code: .guardSuspect, subject: key, level: .warning, title: L("\(app) 访问「\(name)」，已临时守护"),
               reason: L("该程序不在守护列表中"))
    }
    static func guardSuspectConfirmed(app: String, guard name: String, key: String) -> AppNotice {
        AppNotice(code: .guardSuspectConfirmed, subject: key, level: .info, title: L("已将 \(app) 加入「\(name)」的守护"), reason: L("其全部连接按该服务守护"))
    }
    static func guardExitFamily(guard name: String, title: String, detail: String) -> AppNotice {
        AppNotice(code: .guardExitFamily, subject: name, level: .error, title: L("「\(name)」\(title)"), reason: detail)
    }
    static func guardExitBlocked(guard name: String, node: String, state: String, leak: Bool) -> AppNotice {
        AppNotice(code: .guardExitBlocked, subject: name, level: leak ? .critical : .error, title: L("「\(name)」的出口异常，请求已拦截"), reason: "\(node)：\(state)")
    }
    static func guardExitRestored(guard name: String, node: String) -> AppNotice {
        AppNotice(code: .guardExitRestored, subject: name, level: .info, title: L("「\(name)」的出口已恢复"), reason: node)
    }
    static func guardLockdown(_ title: String, who: String, raw: String? = nil) -> AppNotice {
        AppNotice(code: .guardLockdown, level: .critical, title: title, reason: who, raw: raw)
    }
    static func killSwitchConflict(_ other: String) -> AppNotice {
        AppNotice(code: .killSwitchConflict, subject: "killswitch", level: .warning, title: L("断网保护将拦截 \(other) 自身的流量"),
               reason: L("两个代理软件同时运行将冲突"))
    }
    static func killSwitchFailed(raw: String) -> AppNotice {
        AppNotice(code: .killSwitchFailed, subject: "killswitch", level: .critical, title: L("断网保护未开启"), reason: L("Sluice 停止或崩溃时可能直连"), raw: raw)
    }
    static let killSwitchHeld = AppNotice(code: .killSwitchHeld, level: .critical, title: L("增强模式未运行，断网保护保持开启"),
                                       reason: L("受守护的应用不会直连"), action: .showEgressGuard)
    static let killSwitchOn = AppNotice(code: .killSwitchOn, subject: "state", level: .status, title: L("断网保护已开启"))
    static let killSwitchOff = AppNotice(code: .killSwitchOff, subject: "state", level: .status, title: L("断网保护已关闭"))

    // MARK: licence, updates, crashes

    static let licenseStale = AppNotice(code: .licenseStale, subject: "licence", level: .warning, title: L("授权需要同步"), reason: L("超过 7 天未连接授权服务器"))
    static let licenseExpired = AppNotice(code: .licenseExpired, subject: "licence", level: .warning, title: L("授权已到期"), reason: L("续费后可继续使用，配置均已保留"))
    static let licenseSignIn = AppNotice(code: .licenseSignIn, subject: "licence", level: .warning, title: L("登录以开始使用"), reason: L("注册 Sluice 账户可免费试用 14 天"))
    static func updateAvailable(_ version: String, notes: String?) -> AppNotice {
        AppNotice(code: .updateAvailable, subject: "update", level: .info, title: L("Sluice \(version) 可用"),
               fields: notes.map { [.init(label: L("更新说明"), value: $0)] } ?? [])
    }
    static func updateDownloaded(_ version: String, notes: String?) -> AppNotice {
        AppNotice(code: .updateReady, subject: "update", level: .info, title: L("Sluice \(version) 已下载"),
                  reason: L("退出 Sluice 时自动安装，也可立即安装并重新打开"),
                  fields: notes.map { [.init(label: L("更新说明"), value: $0)] } ?? [])
    }
    static let updateReady = AppNotice(code: .updateReady, subject: "update", level: .info, title: L("更新已准备好"))
    static let updateInstalled = AppNotice(code: .updateInstalled, level: .info, title: L("更新已安装"))
    static func updateCheckFailed(raw: String) -> AppNotice {
        AppNotice(code: .updateCheckFailed, level: .warning, title: L("更新检查未完成"), raw: raw)
    }
    static let crashReported = AppNotice(code: .crashReported, level: .warning, title: L("Sluice 上次意外退出"),
                                      reason: L("崩溃报告仅含调用栈与版本，不含配置或访问记录"))

    // MARK: Claude accounts

    static func claudeFolderKept(_ reason: String) -> AppNotice {
        AppNotice(code: .claudeFolderKept, level: .warning, title: L("Claude 账号文件夹未切换"), reason: reason)
    }
    static func claudeRestoreFailed(_ reason: String?) -> AppNotice {
        AppNotice(code: .claudeRestoreFailed, level: .error, title: L("上次使用的 Claude 账号未打开"), reason: reason, action: .showAccounts)
    }
    static func claudeSwitchFailed(_ reason: String?) -> AppNotice {
        AppNotice(code: .claudeSwitchFailed, level: .error, title: L("Claude 账号未切换"), reason: reason, action: .showAccounts)
    }
    static func claudeSessionsSetAside(_ count: Int) -> AppNotice {
        AppNotice(code: .claudeSessionsSetAside, level: .warning, title: String(format: L("合并 Code 会话时有 %lld 项已单独存放"), count),
                  reason: L("同名项已保留较新版本，另一版本未删除"),
                  fields: [.init(label: L("存放文件夹"), value: "~/Library/Application Support/Claude Accounts/.code-sessions-set-aside")])
    }
    static func claudeSessionsShareFailed(raw: String) -> AppNotice {
        AppNotice(code: .claudeSessionsShareFailed, level: .warning, title: L("Code 会话未能共用"),
                  reason: L("会话目录未完成合并，下次切换时继续"), raw: raw)
    }
    static func claudeSessionsUnsaved(_ count: Int, raw: String) -> AppNotice {
        AppNotice(code: .claudeSessionsUnsaved, level: .warning, title: String(format: L("Claude 有 %lld 次未能保存 Code 会话"), count),
                  reason: L("Claude 写入会话列表失败，重启后这些会话可能不在列表中"), raw: raw)
    }
    static func claudeQuota(title: String, reason: String?, exhausted: Bool, key: String) -> AppNotice {
        AppNotice(code: .claudeQuota, subject: key, level: exhausted ? .error : .warning, title: title, reason: reason)
    }
    static func codexQuota(title: String, reason: String?, exhausted: Bool, key: String) -> AppNotice {
        AppNotice(code: .codexQuota, subject: key, level: exhausted ? .error : .warning, title: title, reason: reason)
    }
}

private extension AppNotice {
    mutating func set(_ level: AppEventLevel, _ title: String, _ reason: String?, _ action: NoticeAction?) {
        // A headline: English starts with a capital even when it starts with its subject
        // (“Subscription “Gamma”…”), in footers and the event list too.
        // Node references read as names (`readableNodeReferences`) in every notice the catalog
        // words, the core's problems included (“@六十/日本%2001” in a problem line).
        self.level = level; self.title = Localization.sentence(readableNodeReferences(in: title))
        self.reason = reason.map { readableNodeReferences(in: $0) }; self.action = action
    }
}
