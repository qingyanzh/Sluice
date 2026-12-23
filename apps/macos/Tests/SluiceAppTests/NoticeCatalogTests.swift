import SluiceMenuKit
import XCTest
@testable import SluiceApp

/// The catalog is the only place notice text is written; these keep it complete.
final class NoticeCatalogTests: XCTestCase {
    /// `resources/problem-codes.txt`, which the core's own test checks against `Code`.
    private func coreCodes() throws -> [String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("resources/problem-codes.txt")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    func testEveryCoreCodeHasItsOwnEntry() throws {
        XCTAssertEqual(NoticeCode.core.map(\.rawValue), try coreCodes(), "NoticeCode lists the core's codes in order")
        for code in NoticeCode.core where code != .failed {
            let notice = NoticeCatalog.notice(for: sample(code.rawValue))
            XCTAssertEqual(notice.code, code)
            XCTAssertNotEqual(notice.title, "操作未完成", "\(code.rawValue) falls through to the generic entry")
        }
    }

    /// Every entry, the core's and the app's, follows the copy rules.
    func testEveryNoticeFollowsTheCopyRules() {
        var notices = NoticeCode.core.map { NoticeCatalog.notice(for: sample($0.rawValue)) }
        notices += appSamples()
        // A download the network kept from running names what was not updated.
        notices.append(NoticeCatalog.notice(for: CoreProblem(code: "network.not_ready", subject: .init(kind: "database", name: "地理"), cacheAt: 1_700_000_000, raw: "")))
        let covered = Set(notices.map(\.code))
        XCTAssertEqual(Set(NoticeCode.allCases).subtracting(covered), [], "every code has a sample here")
        let banned = ["请在", "请检查", "请稍", "请重试", "请从", "请允许", "请先", "您", "你", "一下", "直接上网", "稍等片刻", "知道了"]
        for notice in notices where notice.code != .scriptNotification {
            // Names in samples are two characters; the rule is about the words around them.
            XCTAssertLessThanOrEqual(notice.title.count, 24, notice.title)
            XCTAssertFalse(notice.title.hasSuffix("。") || notice.title.hasSuffix("."), notice.title)
            for word in banned { XCTAssertFalse(notice.title.contains(word), "\(notice.title): \(word)") }
            if let reason = notice.reason {
                XCTAssertLessThanOrEqual(reason.count, 40, reason)
                XCTAssertFalse(reason.contains("。"), "one sentence: \(reason)")
                for word in banned { XCTAssertFalse(reason.contains(word), "\(reason): \(word)") }
            }
            if let action = notice.action { XCTAssertLessThanOrEqual(action.title.count, 8, action.title) }
        }
    }

    func testADownloadWaitingForTheNetworkIsNotWordedAsEnhancedModeFailing() {
        let notice = NoticeCatalog.notice(for: CoreProblem(code: "network.not_ready", subject: .init(kind: "database", name: "https://x/geosite.dat"), raw: ""))
        XCTAssertEqual(notice.title, "数据库「geosite.dat」待联网后更新")
        XCTAssertEqual(notice.level, .warning)
        XCTAssertEqual(NoticeCatalog.notice(for: CoreProblem(code: "network.not_ready", raw: "")).title, "网络未就绪，增强模式未启动")
    }

    /// The report that started this: a GLaDOS link answering with a placeholder, nodes kept from yesterday.
    func testASubscriptionWithoutNodesSaysSoAndNamesTheCopyInUse() {
        let yesterday = Int(Date().addingTimeInterval(-86_400).timeIntervalSince1970)
        let notice = NoticeCatalog.notice(for: CoreProblem(code: "fetch.no_nodes", subject: .init(kind: "subscription", name: "测试"),
                                                           cacheAt: yesterday, raw: "download failed (…no usable nodes)"))
        XCTAssertEqual(notice.title, "订阅「测试」未返回可用节点")
        XCTAssertTrue(notice.reason?.hasPrefix("已沿用") == true, notice.reason ?? "")
        XCTAssertTrue(notice.reason?.hasSuffix("订阅链接可能已失效") == true)
        XCTAssertEqual(notice.level, .warning, "a copy is in use")
        XCTAssertEqual(notice.action, .editSubscription("测试"))
        XCTAssertTrue(notice.detail?.contains("原始错误：download failed") == true)
        let none = NoticeCatalog.notice(for: CoreProblem(code: "fetch.timeout", subject: .init(kind: "subscription", name: "新"), raw: "x"))
        XCTAssertEqual(none.reason, "暂无可用副本，服务器未及时响应")
        XCTAssertEqual(none.level, .error, "nothing to fall back on")
    }

    /// The copy in use is dated by `DisplayFormat`, in the interface language and not the
    /// system region: today by its time, an earlier day by the day, another year with it.
    func testTheCopyInUseIsDatedInTheInterfaceLanguage() {
        let saved = (DisplayFormat.locale, DisplayFormat.timeZone)
        DisplayFormat.locale = Locale(identifier: "zh-Hans")
        DisplayFormat.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        defer { (DisplayFormat.locale, DisplayFormat.timeZone) = saved }
        let cached = 1_795_679_602   // 2026-11-26 15:53 in Shanghai
        let sameDay = Date(timeIntervalSince1970: 1_795_694_400), later = Date(timeIntervalSince1970: 1_796_695_200)
        XCTAssertEqual(NoticeCatalog.cachePhrase(cached, now: sameDay), "已沿用今天 15:53 的缓存")
        XCTAssertEqual(NoticeCatalog.cachePhrase(cached, now: later), "已沿用11月26日的缓存")
        XCTAssertEqual(NoticeCatalog.cachePhrase(cached, now: Date(timeIntervalSince1970: 1_799_373_600)), "已沿用2026年11月26日的缓存")
        XCTAssertEqual(NoticeCatalog.cachePhrase(nil, now: later), "暂无可用副本")
    }

    func testAFailedActionTakesItsReasonFromTheCoresProblem() {
        let error = APIError(message: "line 7: unknown policy", problem: CoreProblem(code: "config.line", line: 7, raw: "line 7: unknown policy"))
        let notice = NoticeCatalog.actionFailed("切换配置", error)
        XCTAssertEqual(notice.title, "切换配置未完成")
        XCTAssertEqual(notice.reason, "配置第 7 行有误，unknown policy")
        XCTAssertEqual(notice.raw, "line 7: unknown policy")
        // The app's own words keep their first line as the reason.
        XCTAssertEqual(NoticeCatalog.actionFailed("删除", raw: "规则仍在使用这条订阅").reason, "规则仍在使用这条订阅")
        // Machine text is only the raw detail.
        let machine = NoticeCatalog.actionFailed("停止", raw: "os error 35")
        XCTAssertNil(machine.reason)
        XCTAssertEqual(machine.raw, "os error 35")
    }

    func testCoreCommandOutputIsWordedByItsProblemLine() {
        let output = "error: load config: line 3: bad\n@problem {\"code\":\"config.line\",\"line\":3,\"raw\":\"line 3: bad\"}"
        let notice = NoticeCatalog.actionFailed("启动", coreOutput: output)
        XCTAssertEqual(notice.reason, "配置第 3 行有误，bad")
        XCTAssertEqual(notice.raw, "error: load config: line 3: bad")
        XCTAssertEqual(NoticeCatalog.explain(output).title, "配置第 3 行有误")
    }

    func testARestoreThatDidNotFinishIsCritical() {
        let error = APIError(helperReply: "write failed" + "；恢复原网络设置失败，已保留代理备份，检查系统网络设置")
        XCTAssertEqual(NoticeCatalog.actionFailed("切换代理模式", error).level, .critical)
        XCTAssertNil(APIError(helperReply: "write failed").problem)
    }

    private func sample(_ code: String) -> CoreProblem {
        CoreProblem(code: code, subject: .init(kind: "subscription", name: "测试"), cacheAt: 1_795_679_602, status: 403,
                    count: 3, line: 7, port: 6252, other: "utun6", raw: "raw")
    }

    private func appSamples() -> [AppNotice] {
        typealias C = NoticeCatalog
        return [
            C.actionFailed("切换配置", raw: "配置文件已被移动"), C.apiListenMissing, C.coreMissing, C.coreStartTimeout(raw: nil),
            C.coreStopTimeout, C.coreStarted, C.coreStopped, C.coreExited(status: 9), C.coreAttached,
            C.proxyListening(http: "127.0.0.1:6252", socks: "127.0.0.1:6253"), C.networkChanged(.otherInterface), C.systemBusy,
            C.tunnelDisconnected, C.recoveryRetrying(after: 30, raw: "x"), C.helperNeeded(title: "需要安装代理辅助程序", reason: "切换系统代理和增强模式需要辅助程序，安装时需授权一次", raw: nil),
            C.helperRepairFailed(raw: "x"), C.proxyReclaimed(by: "微信", repeated: true), C.proxyReclaimFailed(by: "微信", raw: "x"),
            C.routesTaken(title: "增强模式的路由被占用", reason: nil, critical: false), C.networkOffline(.make(running: false, path: nil, connectivity: nil, link: false)), C.networkRestored(rechecking: true),
            C.subscriptionUpdated("测试", summary: "+3", leftOut: true), C.fileCopied("测试", subscription: "测试"),
            C.templateRenamed("「甲」→「乙」"), C.templateRenameFailed("「甲」→「乙」", raw: "x"), C.mitmNeedsCertificate("a.cn"),
            C.ruleExists("DOMAIN,a", policy: "直连"), C.regionsRechecked("3 个"), C.scriptUpdated("测试"),
            C.scriptNotification(id: "1", title: "t", subtitle: nil, body: nil),
            C.guardPresetsUpdated(["测试"]), C.guardAppsAdded(["测试"]), C.guardViolation(guard: "测试", target: "a", kind: "b"),
            C.guardLeak(app: "测试", guard: "测试", remote: "1.1.1.1", enhanced: true, key: "k"), C.guardSuspect(app: "测试", guard: "测试", key: "k"),
            C.guardSuspectConfirmed(app: "测试", guard: "测试", key: "k"), C.guardExitFamily(guard: "测试", title: "仅 IPv4，请求已拦截", detail: "出口是 IPv6"),
            C.guardExitBlocked(guard: "测试", node: "测试", state: "异常", leak: false), C.guardExitRestored(guard: "测试", node: "测试"),
            C.guardLockdown("检测到泄漏，已开启断网保护", who: "测试"), C.killSwitchConflict("微信"), C.killSwitchFailed(raw: "x"),
            C.killSwitchHeld, C.killSwitchOn, C.killSwitchOff, C.licenseStale, C.licenseExpired, C.licenseSignIn,
            C.updateAvailable("2.0.6", notes: nil), C.updateReady, C.updateInstalled, C.updateCheckFailed(raw: "x"), C.crashReported,
            C.claudeFolderKept("测试"), C.claudeRestoreFailed(nil), C.claudeSwitchFailed(nil),
            C.claudeSessionsShareFailed(raw: "x"), C.claudeSessionsSetAside(2), C.claudeSessionsUnsaved(3, raw: "x"),
            C.claudeQuota(title: "Claude 额度即将用尽", reason: nil, exhausted: false, key: "k"),
            C.codexQuota(title: "ChatGPT 五小时额度即将用完", reason: nil, exhausted: false, key: "k"),
        ]
    }
}

/// The core's words for a group or rule naming a policy the profile lacks, as the catalog read
/// prints them, say which group and which name (“配置无法读取”).
final class UnknownPolicyNoticeTests: XCTestCase {
    func testTheCatalogReadNamesTheGroupAndTheMissingPolicy() {
        let output = """
        error: group "手选" refers to unknown policy "Stream"
        @problem {"code":"config.unknown_policy","subject":{"kind":"group","name":"手选"},"other":"Stream","raw":"group \\"手选\\" refers to unknown policy \\"Stream\\"","since_ms":0}
        """
        let notice = NoticeCatalog.explain(output)
        XCTAssertEqual(notice.code, .configUnknownPolicy)
        XCTAssertEqual(notice.title, L("策略组「手选」引用了不存在的策略「Stream」"))
        XCTAssertEqual(notice.action, .editGroup("手选"))
    }

    func testARuleSaysItIsARule() {
        let line = #"@problem {"code":"config.unknown_policy","subject":{"kind":"rule","name":"DOMAIN,a.example,Stream"},"other":"Stream","since_ms":0}"#
        let notice = NoticeCatalog.explain(line)
        XCTAssertEqual(notice.title, L("规则引用了不存在的策略「Stream」"))
        XCTAssertTrue(notice.fields.contains { $0.value == L("规则「DOMAIN,a.example,Stream」") })
    }

    /// A refused setting says what was wrong with it (a mistyped DNS server read only “操作未完成”).
    func testAFailureWithoutACodeShowsTheCoresReason() {
        let output = "配置检查未通过，未保存\nbad DNS server \"x y\": must be an IP address\n@problem {\"code\":\"failed\",\"raw\":\"bad DNS server \\\"x y\\\": must be an IP address\",\"since_ms\":0}"
        let notice = NoticeCatalog.explain(output)
        XCTAssertEqual(notice.title, "配置检查未通过，未保存")
        XCTAssertEqual(notice.reason, "DNS 服务器“x y”格式不正确")
        XCTAssertFalse(notice.raw?.contains("@problem") ?? true)
        XCTAssertTrue(notice.raw?.contains("must be an IP address") == true, "the core's own words stay in the details")
    }

    /// A mistyped pattern: the reason is the first thing read, in every place a failed save shows.
    @MainActor func testAMistypedPatternSaysWhatIsWrongWithIt() throws {
        let output = """
        第 52 行有错误，配置未保存
        error: line 52: line 52: regex parse error:
            ^http://a/(bad
                      ^
        error: unclosed group
        @problem {"code":"config.line","line":52,"raw":"line 52: regex parse error:\\n    ^http://host-1.invalid/[REDACTED]\\n              ^\\nerror: unclosed group","since_ms":0}
        """
        let words = "正则表达式无效：左括号“(”没有对应的右括号"
        let notice = NoticeCatalog.explain(output)
        XCTAssertEqual([notice.title, notice.reason], ["配置第 52 行有误", words])
        XCTAssertEqual(NoticeCatalog.sentence(output), "第 52 行有错误，配置未保存 · " + words)
        XCTAssertEqual(NoticeCatalog.actionFailed("移动规则", raw: output).reason, "第 52 行有错误，配置未保存 · " + words)
        XCTAssertEqual(ConfigView.statusSummary(output, saved: true), "第 52 行有错误，配置未保存：" + words)
        try EnglishFixture.run {
            XCTAssertEqual(NoticeCatalog.explain(output).reason, "Invalid regular expression: unclosed group")
        }
        // One the list does not know stays in the core's words, not “内核未载入此配置”.
        let unknown = "@problem {\"code\":\"config.line\",\"line\":3,\"raw\":\"line 3: line 3: odd thing\",\"since_ms\":0}"
        XCTAssertEqual(NoticeCatalog.explain(unknown).reason, "odd thing")
        for (fault, _) in [("unclosed character class", 0), ("repetition operator missing expression", 0), ("something new", 0)] {
            XCTAssertTrue(CoreReason.words("line 1: regex parse error:\n    x\n    ^\nerror: \(fault)")?.hasPrefix("正则表达式无效：") == true, fault)
        }
    }

    /// The core's line for the app (`@problem {…}`) is in no text people see, also when a message
    /// quotes the core's output after words of its own.
    func testTheMachineLineIsNeverShown() {
        let machine = #"@problem {"code":"failed","raw":"节点库里的订阅「A」和这份配置里的订阅「A」同名","since_ms":0}"#
        for raw in ["配置「adv」未通过检查，未作任何修改：error: 同名\n" + machine, "未作任何修改：" + machine, "配置检查未通过，未保存\n" + machine] {
            for notice in [NoticeCatalog.actionFailed("从配置包恢复", raw: raw), NoticeCatalog.explain(raw), AppNotice(code: .failed, level: .error, title: "x", raw: raw)] {
                let shown = [notice.title, notice.reason, notice.detail].compactMap { $0 }.joined(separator: "\n")
                XCTAssertFalse(shown.contains("@problem") || shown.contains("since_ms"), shown)
            }
        }
        XCTAssertEqual(NoticeCatalog.peopleLines("a\n\nb"), "a\n\nb", "other text is left as it is")
    }

    /// Every sentence worded here is one the core still writes, and none is cut off by an earlier one.
    func testTheCoresSentencesAreWordedAndStillExist() throws {
        for (raw, words) in [
            (#"DNS server "1.1.1.x" must be an IP address: invalid IP address syntax"#, "DNS 服务器“1.1.1.x”不是有效的 IP 地址"),
            (#"line 12: unsupported rule type DOMAIN-SUFIX"#, "不支持规则类型 DOMAIN-SUFIX"),
            (#"line 3: lan-allowed-ips "10.0.0/8": bad CIDR address "10.0.0""#, "允许的局域网地址“10.0.0/8”不是有效的 IP 或网段"),
            (#"line 9: bad CIDR prefix in "10.0.0.0/x": invalid digit found in string"#, "网段“10.0.0.0/x”格式不正确，例如 192.168.0.0/16"),
            (#"unsupported group type "selct" (supported: select, url-test)"#, "不支持策略组类型“selct”"),
            (#"line 5: udp must be true or false"#, "udp 只能是 true 或 false"),
            (#"line 2: bad regex "a\"(": regex parse error"#, "正则表达式“a\"(”无效"),
            (#"line 8: bad interval "x""#, "interval 的值“x”无效"),
        ] { XCTAssertEqual(CoreReason.words(raw), words) }
        XCTAssertNil(CoreReason.words("something the list does not know"))

        // An unknown one stays as the core wrote it; both ways the original is in the details.
        let unknown = NoticeCatalog.explain("配置检查未通过，未保存\nodd thing\n@problem {\"code\":\"failed\",\"raw\":\"odd thing\",\"since_ms\":0}")
        XCTAssertEqual(unknown.reason, "odd thing")
        XCTAssertEqual(unknown.raw, "odd thing")
        let line = NoticeCatalog.explain("配置检查未通过，未保存\nline 7: rule needs TYPE,VALUE,POLICY\n@problem {\"code\":\"config.line\",\"line\":7,\"raw\":\"line 7: rule needs TYPE,VALUE,POLICY\",\"since_ms\":0}")
        XCTAssertEqual(line.title, "配置第 7 行有误")
        XCTAssertEqual(line.reason, "规则格式应为“类型,值,策略”")
        XCTAssertTrue(line.raw?.contains("rule needs TYPE") == true)
        XCTAssertEqual(NoticeCatalog.sentence("配置检查未通过，未保存\n@problem {\"code\":\"failed\",\"raw\":\"no DNS server configured\",\"since_ms\":0}"),
                       "配置检查未通过，未保存 · 未配置 DNS 服务器")

        let root = SourceTree.root.appendingPathComponent("../../../src").standardizedFileURL
        let core = try (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension == "rs" }.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        XCTAssertFalse(core.isEmpty)
        for (pattern, _) in CoreReason.sentences.dropLast(4) {
            // The longest run of plain words in the pattern, looked for in the core's source.
            let plain = pattern.replacingOccurrences(of: #"\(\?:[^)]*\)\??|\([^)]*\)|\\.\S*|\^|\$"#, with: "\u{1}", options: .regularExpression)
            let words = plain.components(separatedBy: CharacterSet(charactersIn: "~|\u{1}")).map { $0.trimmingCharacters(in: .whitespaces) }.max { $0.count < $1.count } ?? ""
            XCTAssertTrue(words.count > 2 && core.contains(words), "the core no longer writes: \(pattern) (\(words))")
        }
    }
}
