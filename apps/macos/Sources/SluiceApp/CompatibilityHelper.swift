import CryptoKit
import Foundation
import Security
import SluiceHelperShared

/// One administrator-approved installation, then ordinary XPC calls. The
/// daemon and core live in root-owned storage; no sudoers or password caching.
enum CompatibilityHelper {
    #if arch(arm64)
    static let architecture = "arm64"
    #else
    static let architecture = "x86_64"
    #endif
    static let directory = "/Library/PrivilegedHelperTools/dev.sluice.Sluice"
    static let plistPath = "/Library/LaunchDaemons/\(SluiceHelperInfo.plistName)"

    static func signingInfo(_ url: URL) throws -> [String: Any] {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else {
            throw APIError(message: "辅助程序安装文件签名无效，请重新安装 Sluice")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [String: Any] else { throw APIError(message: "无法读取安装文件签名") }
        return information
    }
    static func hash(_ url: URL) throws -> String {
        guard let data = try signingInfo(url)[kSecCodeInfoUnique as String] as? Data else { throw APIError(message: "安装文件缺少签名哈希") }
        return data.map { String(format: "%02x", $0) }.joined()
    }
    /// The app's own signature does not change while it runs: read it once, not on every
    /// settings render (reading it hashes the whole executable).
    static let needed: Bool = (try? signingInfo(Bundle.main.executableURL!)[kSecCodeInfoTeamIdentifier as String]) == nil
    private static let ownHash: String? = try? hash(Bundle.main.executableURL!)
    static var installed: Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plistAttributes = try? FileManager.default.attributesOfItem(atPath: plistPath),
              let helperAttributes = try? FileManager.default.attributesOfItem(atPath: directory + "/SluiceHelper"),
              let coreAttributes = try? FileManager.default.attributesOfItem(atPath: directory + "/sluice") else { return false }
        return installed(plist: data, plistAttributes: plistAttributes, helperAttributes: helperAttributes, coreAttributes: coreAttributes)
    }

    /// Whether the installed daemon still pins this app build's cdhash. False after
    /// an update, when the ad-hoc cdhash changed and the installed helper must be
    /// reinstalled (one more authorization) before it accepts connections again.
    static var clientHashMatches: Bool {
        guard installed,
              let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let environment = plist["EnvironmentVariables"] as? [String: String],
              let recorded = environment["SLUICE_HELPER_CLIENT_CDHASH"],
              let current = ownHash else { return false }
        return recorded == current
    }

    /// These programs run as root. A successful 0500 installation deliberately
    /// is NOT executable by the app user; check ownership/type/mode instead.
    static func installed(plist data: Data, plistAttributes: [FileAttributeKey: Any],
                          helperAttributes: [FileAttributeKey: Any], coreAttributes: [FileAttributeKey: Any]) -> Bool {
        func protectedFile(_ attributes: [FileAttributeKey: Any], executable: Bool) -> Bool {
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.intValue == 0,
                  let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
                  permissions & 0o022 == 0 else { return false }
            return executable ? permissions & 0o100 != 0 : permissions & 0o004 != 0
        }
        guard protectedFile(plistAttributes, executable: false),
              protectedFile(helperAttributes, executable: true), protectedFile(coreAttributes, executable: true),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              plist["Label"] as? String == SluiceHelperInfo.machService,
              (plist["ProgramArguments"] as? [String]) == [directory + "/SluiceHelper"],
              let environment = plist["EnvironmentVariables"] as? [String: String],
              environment["SLUICE_HELPER_CORE"] == directory + "/sluice",
              let clientHash = environment["SLUICE_HELPER_CLIENT_CDHASH"],
              SluiceHelperInfo.pinnedRequirement(clientHash) != nil else { return false }
        return true
    }

    struct Plan {
        let plist: Data
        let command: String
        /// Removes the running helper and waits until launchd has let go of it. `bootout`
        /// returns while the job is still ending (the helper's core takes seconds to restore
        /// routes and DNS), and loading the same label then fails with "5: Input/output
        /// error": the repair that only worked the second time.
        static let unload = """
            /bin/launchctl bootout system/\(SluiceHelperInfo.machService) 2>/dev/null || true
            waited=0
            while /bin/launchctl print system/\(SluiceHelperInfo.machService) >/dev/null 2>&1 && [ $waited -lt 100 ]; do
                /bin/sleep 0.2
                waited=$((waited + 1))
            done
            """
        /// Loads the installed helper; a launchd still settling is given a few more tries.
        static let load = """
            tries=0
            until /bin/launchctl bootstrap system \(shellQuote(plistPath)); do
                tries=$((tries + 1))
                [ $tries -lt 5 ] || exit 1
                /bin/sleep 1
            done
            """
        init(bundle: URL, helperHash: String, coreHash: String, clientHash: String, plistFile: URL, stageID: String = UUID().uuidString) throws {
            guard [helperHash, coreHash, clientHash].allSatisfy({ SluiceHelperInfo.pinnedRequirement($0) != nil }),
                  UUID(uuidString: stageID) != nil else { throw APIError(message: "无效的辅助程序安装参数") }
            let sourceHelper = bundle.appendingPathComponent("Contents/MacOS/SluiceHelper").path
            let sourceCore = bundle.appendingPathComponent("Contents/Resources/sluice").path
            let client = bundle.appendingPathComponent("Contents/MacOS/Sluice").path
            let plist: [String: Any] = [
                "Label": SluiceHelperInfo.machService,
                "ProgramArguments": [directory + "/SluiceHelper"],
                "MachServices": [SluiceHelperInfo.machService: true],
                // Started at boot, before anyone logs in, so a kill switch that was on is back
                // before login items (guarded apps among them) can connect.
                "RunAtLoad": true,
                "EnvironmentVariables": ["SLUICE_HELPER_CORE": directory + "/sluice", "SLUICE_HELPER_CLIENT": client,
                                         "SLUICE_HELPER_CLIENT_CDHASH": clientHash],
            ]
            self.plist = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let plistHash = SHA256.hash(data: self.plist).map { String(format: "%02x", $0) }.joined()
            let stage = directory + "/.install-" + stageID
            let q = shellQuote
            // Sources may be user-writable: verify only protected staged copies,
            // with the expected hashes captured before the authorization prompt.
            command = """
            set -eu
            /bin/test ! -L /Library/PrivilegedHelperTools
            /bin/test ! -L \(q(directory))
            /bin/test ! -L \(q(plistPath))
            /bin/test ! -L \(q(directory + "/SluiceHelper"))
            /bin/test ! -L \(q(directory + "/sluice"))
            /usr/bin/install -d -o root -g wheel -m 755 \(q(directory))
            /usr/bin/install -d -o root -g wheel -m 700 \(q(stage))
            trap '/bin/rm -rf \(q(stage))' EXIT
            /usr/bin/install -o root -g wheel -m 500 \(q(sourceHelper)) \(q(stage + "/SluiceHelper"))
            /usr/bin/install -o root -g wheel -m 500 \(q(sourceCore)) \(q(stage + "/sluice"))
            /usr/bin/install -o root -g wheel -m 600 \(q(plistFile.path)) \(q(stage + "/helper.plist"))
            for binary in \(q(stage + "/SluiceHelper")) \(q(stage + "/sluice")); do
                architectures=$(/usr/bin/lipo -archs "$binary")
                if [ "$architectures" != \(q(architecture)) ]; then
                    /usr/bin/lipo "$binary" -thin \(q(architecture)) -output "$binary.thin"
                    /bin/mv -f "$binary.thin" "$binary"
                fi
            done
            /usr/bin/codesign --verify --strict -R \(q("=" + SluiceHelperInfo.pinnedRequirement(helperHash)!)) \(q(stage + "/SluiceHelper"))
            /usr/bin/codesign --verify --strict -R \(q("=" + SluiceHelperInfo.pinnedRequirement(coreHash)!)) \(q(stage + "/sluice"))
            actual=$(/usr/bin/shasum -a 256 \(q(stage + "/helper.plist")))
            /bin/test "${actual%% *}" = \(q(plistHash))
            \(Self.unload)
            /usr/bin/install -o root -g wheel -m 500 \(q(stage + "/SluiceHelper")) \(q(directory + "/SluiceHelper"))
            /usr/bin/install -o root -g wheel -m 500 \(q(stage + "/sluice")) \(q(directory + "/sluice"))
            /usr/bin/install -o root -g wheel -m 644 \(q(stage + "/helper.plist")) \(q(plistPath))
            /bin/launchctl enable system/\(SluiceHelperInfo.machService)
            \(Self.load)
            """
        }
    }

    @MainActor static func install() async throws {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard bundle.deletingLastPathComponent().path == "/Applications" else {
            throw APIError(message: "请先将新版 Sluice 安装到「应用程序」文件夹，再安装兼容辅助程序")
        }
        // Signature verification of the app, helper and embedded core can be slow.
        // Finish that file work off the main actor before asking for authorization.
        let (temp, command) = try await Task.detached(priority: .userInitiated) { () throws -> (URL, String) in
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            do {
                let plist = temp.appendingPathComponent("helper.plist")
                let plan = try Plan(bundle: bundle, helperHash: hash(bundle.appendingPathComponent("Contents/MacOS/SluiceHelper")),
                                    coreHash: hash(bundle.appendingPathComponent("Contents/Resources/sluice")),
                                    clientHash: hash(bundle.appendingPathComponent("Contents/MacOS/Sluice")), plistFile: plist)
                try plan.plist.write(to: plist, options: .atomic)
                return (temp, plan.command)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        }.value
        defer { try? FileManager.default.removeItem(at: temp) }
        // A registration macOS will not drop must not stop the repair: the script unloads
        // whatever runs under this label.
        try? await HelperClient.unregisterManagedService()
        _ = try await Privileged.run(command, prompt: installed
            ? L("Sluice 需要更新代理辅助程序（应用更新后要重新授权一次），之后切换代理无需密码。")
            : L("Sluice 需要安装代理辅助程序以切换系统代理和增强模式，之后切换无需密码。"))
        try await HelperClient.waitUntilReady()
    }

    @MainActor static func uninstall() async throws {
        guard installed else { return }
        try await HelperClient.unregisterManagedService()
        _ = try await Privileged.run("""
        set -eu
        /bin/launchctl bootout system/\(SluiceHelperInfo.machService) 2>/dev/null || true
        /bin/rm -f \(shellQuote(plistPath))
        /bin/rm -rf \(shellQuote(directory))
        """)
    }
}
