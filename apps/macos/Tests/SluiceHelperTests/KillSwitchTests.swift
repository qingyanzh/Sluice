import XCTest
import SluiceHelperShared
@testable import SluiceHelper

final class KillSwitchTests: XCTestCase {
    func testRulesLetOnlySluicesOwnUtunAndLocalNetworksThroughAndRefuseEveryoneElse() {
        let rules = KillSwitch.rules(tunnel: "utun7", captiveAgent: nil)
        let lines = rules.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertEqual(lines.count, 7)
        XCTAssertTrue(lines[0].hasPrefix("table <sluice_local> const {"))
        XCTAssertEqual(lines[1], "pass out quick on lo0 proto { tcp, udp } all flags any no state", "local listeners must also send SYN-ACK and established traffic without depending on pf's loopback state lookup")
        XCTAssertEqual(lines[2], "pass out quick on utun7 proto { tcp, udp } all flags any no state",
                       "the tunnel is named by interface: another app's tunnel on the same fake-IP range must not pass")
        XCTAssertEqual(lines[3], "pass out quick proto { tcp, udp } to <sluice_local>")
        XCTAssertEqual(lines[4], "pass out quick proto tcp to <sluice_local> flags any no state",
                       "a listener's SYN-ACK to the local network: without it nobody could connect to this Mac")
        XCTAssertEqual(lines[5], #"anchor "captive" all"#, "a web login's pass, which netops fills from the core's verdict, sits before the block")
        XCTAssertEqual(lines[6], "block return out quick proto { tcp, udp } all", "root and system accounts too")
        XCTAssertFalse(rules.contains("198.18"), "no address-based tunnel exemption")
        for net in ["127.0.0.0/8", "192.168.0.0/16", "fe80::/10"] { XCTAssertTrue(lines[0].contains(net), net) }
    }

    /// Surge held utun6 on 198.18.0.1 while Sluice's core was down; the old
    /// address rule let user traffic out through it. With no Sluice core nothing passes.
    func testWithoutARunningCoreNoTunnelPasses() {
        let lines = KillSwitch.rules(tunnel: nil, captiveAgent: nil).split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertEqual(lines.count, 6)
        XCTAssertFalse(lines.contains { $0.contains("utun") || $0.contains("198.18") })
        XCTAssertEqual(lines.last, "block return out quick proto { tcp, udp } all")
        XCTAssertEqual(KillSwitch.rules(tunnel: "utun7; pass out all"), KillSwitch.rules(tunnel: nil), "an invalid name is no tunnel")
    }

    /// With the kill switch on, the Wi-Fi login window never came and every join asked
    /// for the login again: the system's check was let out only while the core's verdict said
    /// "web login", so it was refused as macOS checked on joining and right after the login.
    /// It now passes at all times, on 80 and 443 only, and by that account only.
    func testTheSystemsWebLoginCheckAlwaysPassesOnItsTwoPortsOnly() {
        for tunnel in ["utun7", nil] {
            let lines = KillSwitch.rules(tunnel: tunnel, captiveAgent: 32).split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
            let check = "pass out quick proto tcp to any port { 80, 443 } user 32 flags any no state"
            XCTAssertTrue(lines.contains(check), "with and without a running core")
            XCTAssertLessThan(lines.firstIndex(of: check)!, lines.firstIndex(of: "block return out quick proto { tcp, udp } all")!)
            XCTAssertEqual(lines.filter { $0.contains("user ") }, [check], "no other account passes")
        }
        XCTAssertFalse(KillSwitch.rules(tunnel: "utun7", captiveAgent: 0).contains("user "), "never root")
    }

    /// A core that runs as the profile's owner passes by its group, which only root can give;
    /// every other process of that account is still refused.
    func testACoreThatRunsAsAUserPassesByItsGroupOnly() {
        let group = SluiceHelperInfo.coreGroup
        let lines = KillSwitch.rules(tunnel: "utun7", group: group, captiveAgent: nil).split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertEqual(lines.count, 8)
        XCTAssertEqual(lines[3], "pass out quick proto { tcp, udp } all group \(group) flags any no state")
        XCTAssertEqual(lines.last, "block return out quick proto { tcp, udp } all", "the group passes before the block")
        XCTAssertEqual(KillSwitch.rules(tunnel: "utun7", group: 20), KillSwitch.rules(tunnel: "utun7"), "only the core's own group")
        XCTAssertEqual(KillSwitch.rules(tunnel: nil, group: 0), KillSwitch.rules(tunnel: nil))
    }

    func testAProcessThatIsNoSplitCoreIsTheWholeCore() {
        // This test process has no child in the core group: it counts as a root-style core.
        XCTAssertEqual(TunnelOwner.core(launched: getpid()), TunnelOwner.Core(tunnel: nil, group: nil))
        XCTAssertEqual(TunnelOwner.identity(of: getpid())?.user, geteuid())
        XCTAssertEqual(TunnelOwner.identity(of: getpid())?.group, getegid())
    }

    func testOnlyAUtunNameIsAcceptedAsTheTunnel() {
        for good in ["utun0", "utun6", "utun12", "utun99999"] { XCTAssertTrue(KillSwitch.valid(interface: good), good) }
        for bad in ["", "utun", "en0", "utun01", "utun-1", "utun1 ", "utun1;", "utun123456", "198.18.0.0/15", "utun１"] {
            XCTAssertFalse(KillSwitch.valid(interface: bad), bad)
        }
    }

    func testTheUtunComesFromTheProcessesOwnControlSocket() {
        XCTAssertEqual(TunnelOwner.interface(control: TunnelOwner.control, unit: 7), "utun6", "the control unit is the interface number plus one")
        XCTAssertEqual(TunnelOwner.interface(control: TunnelOwner.control, unit: 1), "utun0")
        XCTAssertNil(TunnelOwner.interface(control: TunnelOwner.control, unit: 0))
        XCTAssertNil(TunnelOwner.interface(control: "com.apple.network.statistics", unit: 3))
        XCTAssertNil(TunnelOwner.utun(of: getpid()), "this test process holds no utun")
    }
}

extension KillSwitchTests {
    func testReleaseRetainsRecoverableStateUntilEachPfOperationSucceeds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("state").path, token = dir.appendingPathComponent("token").path
        try "198.18.0.0/15".write(toFile: state, atomically: true, encoding: .utf8)
        try "1234\n".write(toFile: token, atomically: true, encoding: .utf8)
        var calls: [[String]] = []
        XCTAssertThrowsError(try KillSwitch.release(stateFile: state, tokenFile: token) { args in
            calls.append(args); return (1, "flush failed")
        })
        XCTAssertEqual(calls, [["-a", KillSwitch.anchor, "-F", "all"]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: state))
        XCTAssertTrue(FileManager.default.fileExists(atPath: token))
        calls = []
        XCTAssertThrowsError(try KillSwitch.release(stateFile: state, tokenFile: token) { args in
            calls.append(args)
            if args.first == "-X" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: state), "the anchor is already empty")
                return (1, "reference failed")
            }
            return (0, "")
        })
        XCTAssertEqual(calls.last, ["-X", "1234"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: state))
        XCTAssertEqual(try String(contentsOfFile: token, encoding: .utf8), "1234\n")
        calls = []
        try KillSwitch.release(stateFile: state, tokenFile: token) { args in calls.append(args); return (0, "") }
        XCTAssertEqual(calls.last, ["-X", "1234"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: token))
    }
}

extension KillSwitchTests {
    func testSameBootRestartPreservesThePfReferenceAndRebootDiscardsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var references = Set<String>(), next = 0
        let runner: ([String], String?) -> (Int32, String) = { args, _ in
            if args == ["-s", "info"] { return (0, references.isEmpty ? "Status: Disabled" : "Status: Enabled for 0 days") }
            if args == ["-E"] { next += 1; references.insert("\(next)"); return (0, "Token : \(next)") }
            if args.first == "-X" { XCTAssertNotNil(references.remove(args[1])) }
            return (0, "")
        }
        try KillSwitch.engage(tunnel: "utun7", directory: root.path, boot: "boot-A", run: runner)
        try KillSwitch.engage(tunnel: "utun7", directory: root.path, boot: "boot-A", run: runner)
        XCTAssertEqual(next, 1, "a daemon restart must not acquire another pf reference")
        let state = root.appendingPathComponent("kill-switch").path, token = state + ".token"
        try KillSwitch.release(stateFile: state, tokenFile: token) { runner($0, nil) }
        XCTAssertTrue(references.isEmpty)
        try KillSwitch.engage(tunnel: "utun7", directory: root.path, boot: "boot-A", run: runner)
        references.removeAll() // reboot resets pf
        try KillSwitch.engage(tunnel: nil, directory: root.path, boot: "boot-B", run: runner)
        XCTAssertEqual(references, ["3"])
        try KillSwitch.release(stateFile: state, tokenFile: token) { runner($0, nil) }
        XCTAssertTrue(references.isEmpty)
    }

    /// A token from an older helper (plain text, no boot recorded) or one whose pf was turned
    /// off by someone else must not stop the switch from enabling pf.
    func testAPlainTokenOrADisabledPfIsNeverTrusted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var enabled = false, takes = 0
        let runner: ([String], String?) -> (Int32, String) = { args, _ in
            if args == ["-s", "info"] { return (0, enabled ? "Status: Enabled for 0 days" : "Status: Disabled") }
            if args == ["-E"] { enabled = true; takes += 1; return (0, "Token : \(takes)") }
            return (0, "")
        }
        let token = root.appendingPathComponent("kill-switch.token").path
        try "4321\n".write(toFile: token, atomically: true, encoding: .utf8)
        try KillSwitch.discardStaleToken(token, boot: "boot-B")
        XCTAssertFalse(FileManager.default.fileExists(atPath: token), "a plain token cannot be placed in time")
        try "4321\n".write(toFile: token, atomically: true, encoding: .utf8)
        try KillSwitch.engage(tunnel: nil, directory: root.path, boot: "boot-B", run: runner)
        XCTAssertEqual(takes, 1, "pf was off: a reference is taken whatever the file says")
        try KillSwitch.engage(tunnel: "utun7", directory: root.path, boot: "boot-B", run: runner)
        XCTAssertEqual(takes, 1, "pf on and our token stored: nothing more")
        enabled = false // `pfctl -d` by another tool
        try KillSwitch.engage(tunnel: "utun7", directory: root.path, boot: "boot-B", run: runner)
        XCTAssertEqual(takes, 2)
        XCTAssertTrue(enabled)
    }
}

extension KillSwitchTests {
    func testPersistedIntentDoesNotProveThatPfEnforcesTheRules() {
        let expected = KillSwitch.normalized("block return out quick proto tcp all\nblock return out quick proto udp all")
        let info: (Int32,String) = (0,"Status: Enabled")
        let rules: (Int32,String) = (0,expected)
        let table: (Int32,String) = (0,KillSwitch.localNetworks.joined(separator:"\n"))
        let root: (Int32,String) = (0,#"anchor "com.apple/*" all"#)
        func verify(wanted:Bool, expected:String?, info:(Int32,String), rules:(Int32,String)) -> KillSwitch.Verification {
            KillSwitch.verification(wanted:wanted,expected:expected,info:info,rules:rules,table:table,root:root,interfaces:(0,"ALL\nlo0\nen0"))
        }
        XCTAssertEqual(verify(wanted:true,expected:expected,info:info,rules:rules),.passed)
        XCTAssertEqual(verify(wanted:true,expected:expected,info:(0,"Status: Disabled"),rules:rules),.degraded)
        XCTAssertEqual(verify(wanted:true,expected:expected,info:info,rules:(0,"")),.degraded)
        XCTAssertEqual(verify(wanted:true,expected:expected,info:info,rules:(0,"pass out all")),.degraded)
        XCTAssertEqual(verify(wanted:true,expected:expected,info:(1,""),rules:rules),.unknown)
        XCTAssertEqual(verify(wanted:true,expected:nil,info:info,rules:rules),.unknown)
        XCTAssertEqual(verify(wanted:false,expected:expected,info:info,rules:rules),.notApplicable)
        XCTAssertEqual(KillSwitch.verification(wanted:true,expected:expected,info:info,rules:rules,table:(0,"0.0.0.0/0"),root:root,interfaces:(0,"ALL\nlo0\nen0")),.degraded)
        XCTAssertEqual(KillSwitch.verification(wanted:true,expected:expected,info:info,rules:rules,table:table,root:(0,""),interfaces:(0,"ALL\nlo0\nen0")),.degraded)
        XCTAssertEqual(KillSwitch.verification(wanted:true,expected:expected,info:info,rules:rules,table:table,root:(0,"pass out quick all\n"+root.1),interfaces:(0,"ALL\nlo0\nen0")),.unknown)
        XCTAssertEqual(KillSwitch.normalized(" # comment\n block   out   all \n"),"block out all")
    }
}


extension KillSwitchTests {
    func testInterfaceSkipCannotMasqueradeAsEnforcement() {
        let expected = "block out all"
        func verify(_ output: String, status: Int32 = 0) -> KillSwitch.Verification {
            KillSwitch.verification(wanted:true, expected:expected, info:(0,"Status: Enabled"), rules:(0,expected),
                table:(0,KillSwitch.localNetworks.joined(separator:"\n")), root:(0,#"anchor "com.apple/*" all"#), interfaces:(status,output))
        }
        XCTAssertEqual(verify("ALL\nlo0\nen0\nutun7"), .passed)
        XCTAssertEqual(verify("No ALTQ support in kernel\nALTQ related functions disabled\nALL\nlo0 (skip)\nen0"), .passed)
        for name in ["en0", "utun7", "bridge0"] {
            XCTAssertEqual(verify("ALL\nlo0\n" + name + " (skip)"), .degraded)
        }
        XCTAssertEqual(verify("ALL (skip)\nlo0\nen0"), .degraded)
        for bad in ["", "ALL\nen0", "lo0\nen0", "ALL\nlo0\nen0 (unknown)", "ALL\nlo0\nen0 (skip) extra", "ALL\nlo0\nlo0", "ALL\nlo0\nwarning: truncated"] {
            XCTAssertEqual(verify(bad), .unknown, bad)
        }
        XCTAssertEqual(verify("ALL\nlo0\nen0", status:1), .unknown)
    }
}
