import Foundation

/// The XPC interface between the app and the privileged helper (docs/architecture.md section 8).
/// Replies may be sent from any thread, as XPC allows; hence `@Sendable` reply blocks.
@objc public protocol SluiceHelperProtocol {
    /// Handshake: the helper's version and the uid it runs as.
    func hello(reply: @escaping @Sendable (_ version: String, _ uid: Int32) -> Void)
    /// Runs `sluice run <config>` as root. The core binary is fixed by the helper (never chosen
    /// by the caller); `appPID` is watched. When that process ends without stopping the core (a
    /// crash, a force quit), the core and the system proxy stay as they are until an app adopts
    /// them (`adopt`) or asks to stop: the proxy is not dropped because the app went away.
    /// Replies with the core's PID and the log file it writes to, or an error message.
    func start(config: String, appPID: Int32, reply: @escaping @Sendable (_ pid: Int32, _ log: String, _ error: String?) -> Void)
    /// Stops the core with SIGINT so it restores routes and DNS; replies once it has exited.
    func stop(reply: @escaping @Sendable (_ error: String?) -> Void)
    /// Only loopback listeners and bounded ports are accepted by the helper.
    func setSystemProxy(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int,
                        reply: @escaping @Sendable (_ error: String?) -> Void)
    /// Restores only the helper's recorded proxy changes, independent of core lifetime.
    func restoreSystemProxy(reply: @escaping @Sendable (_ error: String?) -> Void)
    /// PID of the running core, or 0.
    func status(reply: @escaping @Sendable (_ pid: Int32) -> Void)
    /// The egress guard's kill switch: while on, user processes may send TCP and UDP only from
    /// `tunnelSource` (the fake-IP range, an IPv4 CIDR) or to local networks. It stays on when
    /// the core exits and across reboots until it is turned off.
    func setKillSwitch(enabled: Bool, tunnelSource: String, reply: @escaping @Sendable (_ error: String?) -> Void)
    func killSwitchStatus(reply: @escaping @Sendable (_ enabled: Bool) -> Void)
    /// The relaunched app takes over the running core and the system proxy it holds: they are
    /// watched against `appPID` and owned by this connection from now on. Replies with the
    /// core's PID, or 0 when no core runs.
    func adopt(appPID: Int32, reply: @escaping @Sendable (_ pid: Int32) -> Void)
    /// Appends to one stream of the protected log store (`HelperLogStream`) for what does not
    /// pass through the helper: a core the app runs itself and the app's event journal. At most
    /// `HelperLogStream.maxChunk` bytes per call. Replies with an error message or nil.
    func appendLog(stream: String, data: Data, reply: @escaping @Sendable (_ error: String?) -> Void)
}

/// The streams of the protected log store in `/Library/Logs/Sluice`: each is `<name>.log` plus its `<name>-<UTC>.log.gz` archives.
public enum HelperLogStream: String, CaseIterable, Sendable {
    case core, events
    public static let directory = "/Library/Logs/Sluice"
    public static let maxChunk = 1 << 20
}

/// The helper could not begin a proxy transaction. It made no preference or journal writes.
public struct SystemProxyPreferencesBusy: LocalizedError {
    // A distinct reply on the existing string-based RPC. Older clients can display it.
    public static let reply = "macOS 正在更新网络设置，稍后重试"

    public init() {}
    public var errorDescription: String? { Self.reply }
}

/// Endings of helper replies that leave the Mac's network changed. The string RPC carries
/// them; the helper writes them only through these constants and the app reads them only
/// through `leavesNetworkChanged`, so the two sides cannot drift apart.
public enum HelperReply {
    public static let restoreFailed = "；恢复原网络设置失败，已保留代理备份，检查系统网络设置"
    /// The helper refused to turn the system proxy on without a port (it changed nothing).
    public static let noProxyPort = "无可用的代理监听端口"
    public static func coreNotExited(_ pid: Int32) -> String { "core \(pid) did not exit after SIGKILL" }
    private static let coreNotExitedEnding = "did not exit after SIGKILL"

    public static func leavesNetworkChanged(_ reply: String) -> Bool {
        reply.hasSuffix(restoreFailed) || reply.hasSuffix(coreNotExitedEnding)
    }
}

public enum SluiceHelperInfo {
    public static let machService = "dev.sluice.Sluice.helper"
    public static let plistName = "dev.sluice.Sluice.helper.plist"
    /// 8: starts at boot (`RunAtLoad`) and pins ad-hoc callers to a hardened build's cdhash.
    /// 9: starts the core as `run --as-owner`, so it runs as the profile's owner with root only
    /// in its netops half, and lets that core's group through the kill switch.
    /// 10: keeps its logs in a protected store (archives, `SF_NOUNLINK`, 7-day retention) and
    /// takes the app's own log streams through `appendLog`.
    /// 11: starts the core only for a profile the client's own account owns (no other user's
    /// profile, no root-owned file unless the client is root), resolved and checked first.
    public static let version = "11"
    /// The effective group of a core that runs as a user (the kernel's `privileged::CORE_GID`).
    /// No group record has it; only root can give it to a process.
    public static let coreGroup: gid_t = 1_397_506_885
    public static let logPath = HelperLogStream.directory + "/core.log"

    public static func pinnedRequirement(_ hash: String) -> String? {
        guard hash.count == 40, hash.unicodeScalars.allSatisfy({ "0123456789abcdef".unicodeScalars.contains($0) }) else { return nil }
        return "cdhash H\"\(hash)\""
    }

    public static func interface() -> NSXPCInterface {
        NSXPCInterface(with: SluiceHelperProtocol.self)
    }
}
