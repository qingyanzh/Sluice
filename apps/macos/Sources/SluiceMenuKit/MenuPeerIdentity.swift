import Foundation
import Security
import Darwin

/// Shared policy for requests and replies. Resolve symlinks before comparing boundaries;
/// a sibling bundle or a nested app outside our enclosing app is never a peer.
public enum MenuPeerIdentity {
    public static func enclosingApp(executable: String) -> String? {
        let path = URL(fileURLWithPath: executable).standardizedFileURL.resolvingSymlinksInPath().path
        let components = path.split(separator: "/").map(String.init)
        guard let end = components.firstIndex(where: { $0.hasSuffix(".app") }),
              components.count > end + 3, components[end + 1] == "Contents" else { return nil }
        return "/" + components[...end].joined(separator: "/")
    }

    public static func accepts(executable: String, ownExecutable: String, team: String?, requiredTeam: String?) -> Bool {
        guard let own = enclosingApp(executable: ownExecutable), enclosingApp(executable: executable) == own else { return false }
        if let requiredTeam { return !requiredTeam.isEmpty && team == requiredTeam }
        return true
    }

    public static var isBundled: Bool {
        guard let path = Bundle.main.executableURL?.path, let app = enclosingApp(executable: path),
              ["dev.sluice.Sluice", MenuBridgeNames.helperBundleIdentifier].contains(Bundle.main.bundleIdentifier ?? "") else { return false }
        return Bundle(url: URL(fileURLWithPath: app))?.bundleIdentifier == "dev.sluice.Sluice"
    }

    /// Resolve the *message's* process instance, not an untrusted PID from its JSON.
    /// Audit-token guest lookup also prevents a recycled PID from satisfying signing checks.
    static func accepts(token: audit_token_t) -> Bool {
        let pid = Int32(bitPattern: token.val.5)
        guard isBundled, pid > 0, let ownPath = Bundle.main.executableURL?.path else { return false }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        var token = token
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        var peer: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &peer) == errSecSuccess, let peer else { return false }
        var own: SecCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own else { return false }
        func signingInfo(_ code: SecCode) -> [String: Any]? {
            var info: CFDictionary?
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
            guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
            return info as? [String: Any]
        }
        guard let ownInfo = signingInfo(own), let peerInfo = signingInfo(peer) else { return false }
        let requiredTeam = ownInfo[kSecCodeInfoTeamIdentifier as String] as? String
        let peerTeam = peerInfo[kSecCodeInfoTeamIdentifier as String] as? String
        guard accepts(executable: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), ownExecutable: ownPath, team: peerTeam, requiredTeam: requiredTeam) else { return false }
        return requiredTeam == nil || SecCodeCheckValidity(peer, [], nil) == errSecSuccess
    }
}
