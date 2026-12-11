import XCTest
@testable import SluiceApp

final class TakeoverKeeperTests: XCTestCase {
    /// Guarded apps that read the system proxy send their traffic wherever it points, so it is
    /// taken back at once every time: never a pause that would let them go elsewhere.
    func testTheSystemProxyIsTakenBackAtOnceAndAtMostOnceASecond() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var pacer = ProxyReclaimPacer()
        XCTAssertEqual(pacer.delay(now: t0), 0)
        pacer.noteReclaim(now: t0)
        XCTAssertEqual(pacer.delay(now: t0.addingTimeInterval(0.25)), 0.75, accuracy: 0.001, "two programs never rewrite it in a tight loop")
        XCTAssertEqual(pacer.delay(now: t0.addingTimeInterval(2)), 0)
        for i in 1...5 { pacer.noteReclaim(now: t0.addingTimeInterval(Double(i) * 2)) }
        XCTAssertTrue(pacer.repeated(now: t0.addingTimeInterval(11)), "a program that keeps taking it gets a stronger notice")
        XCTAssertEqual(pacer.delay(now: t0.addingTimeInterval(12)), 0, "but never a longer pause")
        XCTAssertFalse(pacer.repeated(now: t0.addingTimeInterval(400)))
    }

    func testTheProgramIsNamedByItsAppOrItsSystemExtensionsApp() {
        let running: [(String?, String?)] = [("com.nssurge.surge-mac", "Surge"), ("com.apple.finder", "Finder")]
        XCTAssertEqual(ProxyIntruder.name(path: "/Applications/Surge.app/Contents/MacOS/Surge", running: running), "Surge")
        XCTAssertEqual(ProxyIntruder.name(path: "/Library/SystemExtensions/29522A6B/com.nssurge.surge-mac.ne.systemextension/Contents/MacOS/com.nssurge.surge-mac.ne", running: running), "Surge",
                       "a system extension is named after the running app it belongs to")
        XCTAssertEqual(ProxyIntruder.name(path: "/Library/SystemExtensions/1/com.example.vpn.tunnel.systemextension/Contents/MacOS/x", running: running), "com.example.vpn.tunnel")
        XCTAssertEqual(ProxyIntruder.name(path: "/usr/local/bin/sing-box", running: running), "sing-box")
        XCTAssertNil(ProxyIntruder.name(path: nil, running: running))
    }

    func testARouteTakeoverSaysWhoAndWhetherSluiceHasItBack() throws {
        let json = #"{"kind":"routes","items":[{"net":"0.0.0.0/1","interface":"utun6","restored":true,"pid":89359,"process_path":"/Applications/Surge.app/Contents/MacOS/Surge"},{"net":"128.0.0.0/1","interface":"utun6","restored":true,"pid":89359,"process_path":"/Applications/Surge.app/Contents/MacOS/Surge"}]}"#
        let event = try JSONDecoder().decode(RouteTakeoverEvent.self, from: Data(json.utf8))
        let name = { (path: String?) in ProxyIntruder.name(path: path, running: []) }
        let restored = event.notice(name: name, killSwitchOn: true)
        XCTAssertEqual(restored.title, "Surge 占用了增强模式的路由，已恢复")
        XCTAssertFalse(restored.critical)
        let stuck = RouteTakeoverEvent(kind: "routes", items: [.init(net: "0.0.0.0/1", interface: "utun9", restored: false, pid: nil, processPath: nil)])
        let held = stuck.notice(name: name, killSwitchOn: true)
        XCTAssertTrue(held.critical)
        XCTAssertEqual(held.title, "utun9 的路由比 Sluice 更具体，无法恢复", "an unknown owner is named by its interface")
        XCTAssertTrue(held.hint.contains("断网保护已阻止"))
        XCTAssertTrue(stuck.notice(name: name, killSwitchOn: false).hint.contains("将经 utun9 发出"), "without the kill switch it says traffic leaves there")
    }

    /// 2026-11-25: easygpt-locale-helper had a PAC file enabled on top of the manual proxies.
    /// A PAC file wins for apps that read it, so the proxy is not Sluice's.
    func testAnEnabledPACFileOrAutoDiscoveryIsAnotherProgramsProxy() {
        let sluice = """
        HTTPEnable : 1
        HTTPProxy : 127.0.0.1
        HTTPPort : 6252
        HTTPSEnable : 1
        HTTPSProxy : 127.0.0.1
        HTTPSPort : 6252
        SOCKSEnable : 1
        SOCKSProxy : 127.0.0.1
        SOCKSPort : 6253
        """
        XCTAssertTrue(SystemProxy.parseStatus(sluice, http: "127.0.0.1:6252", socks: "127.0.0.1:6253").isSluice)
        let pac = SystemProxy.parseStatus(sluice + "\nProxyAutoConfigEnable : 1\nProxyAutoConfigURLString : http://127.0.0.1:25601/x.pac",
                                          http: "127.0.0.1:6252", socks: "127.0.0.1:6253")
        XCTAssertFalse(pac.isSluice)
        XCTAssertTrue(pac.hasSluiceProxy, "Sluice's own entries are still there")
        XCTAssertEqual(pac.otherAddresses, ["PAC http://127.0.0.1:25601/x.pac"])
        XCTAssertFalse(SystemProxy.parseStatus(sluice + "\nProxyAutoDiscoveryEnable : 1", http: "127.0.0.1:6252", socks: "127.0.0.1:6253").isSluice)
        XCTAssertTrue(SystemProxy.parseStatus(sluice + "\nProxyAutoConfigEnable : 0\nProxyAutoDiscoveryEnable : 0", http: "127.0.0.1:6252", socks: "127.0.0.1:6253").isSluice)
    }

    /// 2026-11-25: lsof printed EasyGPT.app's easygpt-locale-helper as "easygpt-l".
    func testAProxyListenerIsNamedByItsAppNotLsofsShortName() {
        let owner = ListenConflict.Owner(process: "easygpt-l", pid: 93691)
        XCTAssertEqual(ProxyIntruder.name(owner: owner, path: "/Applications/EasyGPT.app/Contents/MacOS/easygpt-locale-helper", running: []), "EasyGPT")
        XCTAssertEqual(ProxyIntruder.name(owner: owner, path: nil, running: []), "easygpt-l", "without a path lsof's name is all there is")
        XCTAssertNotNil(ProxyIntruder.executable(pid: getpid()))
    }

    /// EasyGPT's helper wrote one network service after another; the reclaim in the middle
    /// failed and nothing tried again. A failure is retried, and only reported after the retry.
    @MainActor func testAFailedReclaimIsTriedAgainAndOnlyThenReported() async {
        var calls: [Int] = []
        var slept: [TimeInterval] = []
        await ProxyReclaimPacer.keepTrying(attempt: { failures in calls.append(failures); return calls.count == 3 },
                                           changedMeanwhile: { false }, sleep: { slept.append($0) })
        XCTAssertEqual(calls, [0, 1, 2], "the failure count says when to report: not on the first failure")
        XCTAssertEqual(slept, [1, 2])

        calls = []; slept = []
        await ProxyReclaimPacer.keepTrying(attempt: { calls.append($0); return false }, changedMeanwhile: { false }, sleep: { slept.append($0) })
        XCTAssertEqual(calls.count, ProxyReclaimPacer.maxFailures, "then it waits for the next change")
        XCTAssertEqual(slept.last, 30)
    }

    @MainActor func testAChangeDuringAReclaimIsCheckedWhenItEnds() async {
        var calls = 0
        var pending = [true, false]   // the settings changed once while the first attempt ran
        await ProxyReclaimPacer.keepTrying(attempt: { _ in calls += 1; return true },
                                           changedMeanwhile: { pending.isEmpty ? false : pending.removeFirst() }, sleep: { _ in })
        XCTAssertEqual(calls, 1, "a change before the first attempt is covered by it")
        calls = 0
        var flags = [false, true, false]
        await ProxyReclaimPacer.keepTrying(attempt: { _ in calls += 1; return true },
                                           changedMeanwhile: { flags.isEmpty ? false : flags.removeFirst() }, sleep: { _ in })
        XCTAssertEqual(calls, 2)
    }
}
