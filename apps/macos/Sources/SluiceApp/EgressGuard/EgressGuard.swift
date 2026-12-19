import SluiceMenuKit
import AppKit
import Foundation
import SwiftUI
import SluiceHelperShared

/// The `[Egress Guard]` section as the app edits it. Sluice owns this section: saving
/// rewrites it whole, other sections stay as they are. The core enforces it (`src/guard.rs`).
struct EgressGuardSettings: Equatable {
    struct Entry: Equatable, Identifiable {
        var name: String
        var apps: [String] = []
        var domains: [String] = []
        var policy = ""
        var expect: [String] = []
        var probe: String?
        var udp = false
        var quicOnly = false
        var udpMode: GuardUDPMode {
            get { udp ? (quicOnly ? .quic : .allow) : .block }
            set { udp = newValue != .block; quicOnly = newValue == .quic }
        }
        /// Limits the app match to these destination ports (`ports=80,443`).
        var ports: [Int] = []
        /// Route mode picks the path; watch mode (default) follows the rules and only checks.
        var route = false
        /// Route mode: the exit nodes, in order of preference: policy groups and single nodes.
        var nodes: [String] = []
        /// Shared hosts guarded only for a program that just used this guard's domains.
        var companions: [String] = []
        /// Address ranges the service owns, guarded for every program (`ips=`).
        var ips: [String] = []
        /// The vendor's code-signing Team IDs: every program it signed is the service's (`teams=`).
        var teams: [String] = []
        /// Which address the exit uses (`exit-family=`): "ipv4", "ipv6", "any" (the node's
        /// choice, picked as such), or nil when never chosen (the core treats it as "any").
        var exitFamily: String?
        var id: String { name }

        /// The family the allowed exits are all in, if they are: a guard whose exits are only
        /// IPv4 addresses means an IPv4 exit.
        var allowedFamily: String? {
            let families = Set(expect.map { $0.contains(":") ? "ipv6" : "ipv4" })
            return families.count == 1 ? families.first : nil
        }

        /// `name = apps="…", domains="…", policy=…, expect-ip="…"[, probe=…][, udp=allow]`
        var line: String {
            var parts: [String] = []
            if !apps.isEmpty { parts.append("apps=\"\(apps.joined(separator: ","))\"") }
            if !domains.isEmpty { parts.append("domains=\"\(domains.joined(separator: ","))\"") }
            if route {
                parts.append("mode=route")
                parts.append("nodes=\"\(nodes.joined(separator: ","))\"")
            } else if !policy.isEmpty { parts.append("policy=\(Self.quoted(policy))") }
            parts.append("expect-ip=\"\(expect.joined(separator: ","))\"")
            if let probe, !probe.isEmpty { parts.append("probe=\(Self.quoted(probe))") }
            if udp { parts.append(quicOnly ? "udp=quic" : "udp=allow") }
            if !ports.isEmpty, !apps.isEmpty { parts.append("ports=\"\(ports.map(String.init).joined(separator: ","))\"") }
            if !companions.isEmpty, !domains.isEmpty { parts.append("companions=\"\(companions.joined(separator: ","))\"") }
            if !ips.isEmpty { parts.append("ips=\"\(ips.joined(separator: ","))\"") }
            if !teams.isEmpty { parts.append("teams=\"\(teams.joined(separator: ","))\"") }
            // The core refuses a family none of the allowed exits is in; leave it out then.
            if exitFamily == "any" { parts.append("exit-family=any") }
            else if let exitFamily, expect.contains(where: { $0.contains(":") == (exitFamily == "ipv6") }) { parts.append("exit-family=\(exitFamily)") }
            return "\(name) = \(parts.joined(separator: ", "))"
        }

        private static func quoted(_ value: String) -> String { value.contains(where: { $0 == "," || $0 == " " }) ? "\"\(value)\"" : value }

        var problem: String? {
            let values = [name, policy, probe ?? ""] + apps + domains + expect + nodes + companions + ips + teams
            if values.contains(where: { $0.contains(where: { $0.isNewline || $0 == "\"" }) }) {
                return L("守护字段不能包含双引号或换行")
            }
            if name.isEmpty || ["#", ";", "//", "["].contains(where: name.hasPrefix) || name.contains(where: { ",=".contains($0) }) {
                return L("守护名称无效")
            }
            return nil
        }

        var preset: EgressGuardPreset? { EgressGuardPreset.all.first { $0.id == name } }
        /// A preset's name, else the first app's own name, else the entry's name.
        var title: String {
            if let preset { return preset.title }
            if let app = apps.first, let url = AppLookup.url(for: app) {
                return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            return name
        }
    }

    var strict = true
    var recheck: Int?
    /// Guarded names answered by Sluice's DNS for every type, never upstream.
    var localDNS = true
    var ech = false
    /// Strict mode: apps' own encrypted DNS refused.
    var blockEncryptedDNS = true
    /// Strict mode: the kill switch while Sluice is not carrying traffic.
    var killSwitch = true
    /// Enhanced mode routes IPv6 into the tunnel even before this network has any.
    var blockIPv6Bypass = true
    /// A browser's WebRTC address discovery (STUN/TURN over UDP) never goes DIRECT.
    var blockWebRTCLeak = true
    var entries: [Entry] = []

    init(_ text: String) {
        var inside = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") { inside = line == "[Egress Guard]"; continue }
            guard inside, !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";"), let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "strict": strict = !["false", "0"].contains(value.lowercased())
            case "ech": ech = ["true", "1"].contains(value.lowercased())
            case "local-dns": localDNS = !["false", "0"].contains(value.lowercased())
            case "block-encrypted-dns": blockEncryptedDNS = !["false", "0"].contains(value.lowercased())
            case "kill-switch": killSwitch = !["false", "0"].contains(value.lowercased())
            case "block-ipv6-bypass": blockIPv6Bypass = !["false", "0"].contains(value.lowercased())
            case "block-webrtc-leak": blockWebRTCLeak = !["false", "0"].contains(value.lowercased())
            case "recheck": recheck = Int(value)
            default:
                var entry = Entry(name: name)
                for part in Self.split(value) {
                    guard let eq = part.firstIndex(of: "=") else { continue }
                    let key = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                    var v = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                    let list = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    switch key {
                    case "apps": entry.apps = list
                    case "domains": entry.domains = list
                    case "policy": entry.policy = v
                    case "expect-ip": entry.expect = list
                    case "probe": entry.probe = v
                    case "udp": entry.udp = v == "allow" || v == "quic"; entry.quicOnly = v == "quic"
                    case "ports": entry.ports = list.compactMap { Int($0) }
                    case "mode": entry.route = v == "route"
                    case "companions": entry.companions = list
                    case "ips": entry.ips = list
                    case "teams": entry.teams = list.map { $0.uppercased() }
                    case "exit-family":
                        let family = v.lowercased()
                        entry.exitFamily = ["ipv4", "4"].contains(family) ? "ipv4" : ["ipv6", "6"].contains(family) ? "ipv6" : family == "any" ? "any" : nil
                    case "nodes": entry.nodes = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    default: break
                    }
                }
                if entry.route, entry.nodes.isEmpty, !entry.policy.isEmpty { entry.nodes = [entry.policy]; entry.policy = "" }
                entries.append(entry)
            }
        }
    }

    /// Splits on commas outside double quotes.
    static func split(_ s: String) -> [String] {
        var out: [String] = [], current = "", quoted = false
        for c in s {
            if c == "\"" { quoted.toggle() }
            if c == ",", !quoted { out.append(current.trimmingCharacters(in: .whitespaces)); current = "" } else { current.append(c) }
        }
        out.append(current.trimmingCharacters(in: .whitespaces))
        return out.filter { !$0.isEmpty }
    }

    /// `text` with the section replaced (or removed when there is nothing to guard).
    func applied(to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[Egress Guard]" }) {
            var end = lines.count
            for i in (header + 1)..<lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("["), t.hasSuffix("]") { end = i; break }
            }
            lines.removeSubrange(header..<end)
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty, lines.count > 1 { lines.removeLast() }
            lines.append("")
        }
        guard !entries.isEmpty else { return lines.joined(separator: "\n") }
        if lines.last?.isEmpty == false { lines.append("") }
        lines.append("[Egress Guard]")
        lines.append("strict = \(strict ? "true" : "false")")
        lines.append("kill-switch = \(killSwitch ? "true" : "false")")
        lines.append("block-encrypted-dns = \(blockEncryptedDNS ? "true" : "false")")
        if ech { lines.append("ech = true") }
        lines.append("local-dns = \(localDNS ? "true" : "false")")
        lines.append("block-ipv6-bypass = \(blockIPv6Bypass ? "true" : "false")")
        lines.append("block-webrtc-leak = \(blockWebRTCLeak ? "true" : "false")")
        if let recheck { lines.append("recheck = \(recheck)") }
        lines.append(contentsOf: entries.map(\.line))
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Which guard covers `host`, for request lists.
    func entry(covering host: String) -> Entry? {
        let host = host.lowercased()
        return entries.first { $0.domains.contains { host == $0.lowercased() || host.hasSuffix("." + $0.lowercased()) } }
    }
}

/// A service people commonly guard, with its apps, domains and a probe on its own edge.
struct EgressGuardPreset: Identifiable, Equatable {
    let id: String
    let title: String
    var apps: [String]
    var domains: [String]
    /// Answers with the caller's address from the service's own edge when it has one.
    let probe: String?
    var ports: [Int] = []
    /// Shared hosts the service's pages and tools also use (statistics, sign-in, bot checks):
    /// guarded only for the program that just used the service, never for every app.
    var companions: [String] = []
    /// Address ranges the service owns; connections to them are guarded from every program.
    var ips: [String] = []
    /// Bundle identifier prefixes the vendor owns: an installed or connecting app under one of
    /// them is the service's, and the six-hourly scan adds it to the guard (`GuardAppScan`).
    var appPrefixes: [String] = []
    /// Code-signing Team IDs, only for vendors whose every app is this service (not Google,
    /// whose Team ID also signs Chrome).
    var teams: [String] = []

    /// Shown first when choosing; the rest wait under “更多服务”.
    static let commonIDs: Set<String> = ["chatgpt", "claude", "gemini", "grok", "muse", "cursor", "telegram", "mail"]
    var isCommon: Bool { Self.commonIDs.contains(id) }

    /// Built-in presets with what the online list added since and without what it retired
    /// (`GuardPresetFeed`).
    static var all: [EgressGuardPreset] {
        builtIn.map { preset in
            let feed = GuardPresetFeed.entry(for: preset.id)
            var merged = preset
            for domain in feed.domains where !merged.domains.contains(domain) { merged.domains.append(domain) }
            for app in feed.apps where !merged.apps.contains(app) { merged.apps.append(app) }
            for host in feed.companions where !merged.companions.contains(host) { merged.companions.append(host) }
            for prefix in feed.appPrefixes where !merged.appPrefixes.contains(prefix) { merged.appPrefixes.append(prefix) }
            for range in feed.ips where !merged.ips.contains(range) { merged.ips.append(range) }
            for team in feed.teams where !merged.teams.contains(team) { merged.teams.append(team) }
            merged.teams.removeAll { feed.retiredTeams.contains($0) }
            merged.ips.removeAll { feed.retiredIPs.contains($0) }
            merged.domains.removeAll { feed.retired.contains($0) }
            merged.companions.removeAll { feed.retired.contains($0) }
            merged.apps.removeAll { feed.retiredApps.contains($0) }
            return merged
        }
    }

    /// Whether an app is the vendor's, by its bundle identifier.
    func owns(app bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return apps.contains(id) || appPrefixes.contains { id.hasPrefix($0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) + ".") }
    }

    static let builtIn: [EgressGuardPreset] = base.map { preset in
        var preset = preset
        preset.companions = builtInCompanions[preset.id] ?? []
        preset.appPrefixes = builtInAppPrefixes[preset.id] ?? []
        preset.ips = builtInIPs[preset.id] ?? []
        preset.teams = builtInTeams[preset.id] ?? []
        return preset
    }

    /// Team IDs read from the vendors' signed apps (`codesign -dv`): Anthropic signs Claude and
    /// Claude Code, OpenAI ChatGPT, Codex and its helpers, Telegram FZ-LLC Telegram Desktop.
    private static let builtInTeams: [String: [String]] = [
        "chatgpt": ["2DC432GLL2"], "claude": ["Q6L2SF6YDW"], "telegram": ["C67CF9S4VU"],
    ]

    /// Address ranges each service publishes for itself. Telegram connects to its data centres
    /// by address, so these guard it from any client (https://core.telegram.org/resources/cidr.txt).
    private static let builtInIPs: [String: [String]] = [
        "telegram": ["91.108.56.0/22", "91.108.4.0/22", "91.108.8.0/22", "91.108.16.0/22", "91.108.12.0/22", "149.154.160.0/20",
                     "91.105.192.0/23", "91.108.20.0/22", "185.76.151.0/24",
                     "2001:b28:f23d::/48", "2001:b28:f23f::/48", "2001:67c:4e8::/48", "2001:b28:f23c::/48", "2a0a:f280::/32"],
    ]

    /// Hosts shared with other services; see `companions`.
    private static let builtInCompanions: [String: [String]] = [
        "chatgpt": ["browser-intake-datadoghq.com", "statsigapi.net", "featuregates.org", "featureassets.org",
                    "prodregistryv2.org", "challenges.cloudflare.com", "intercom.io", "intercomcdn.com"],
        "claude": ["datadoghq.com", "sentry.io", "challenges.cloudflare.com", "intercom.io", "intercomcdn.com", "segment.io", "segment.com"],
        "gemini": ["oauth2.googleapis.com", "www.googleapis.com", "play.googleapis.com", "accounts.google.com", "apis.google.com",
                   "ogs.google.com", "gstatic.com"],
        "perplexity": ["challenges.cloudflare.com"],
        "poe": ["challenges.cloudflare.com"],
        "copilot": ["api.github.com"],
    ]

    /// Bundle identifier prefixes each vendor owns; see `appPrefixes`.
    private static let builtInAppPrefixes: [String: [String]] = [
        "chatgpt": ["com.openai."], "claude": ["com.anthropic."], "gemini": ["com.google.gemini", "com.google.antigravity"],
        "grok": ["ai.x.", "com.xai."], "cursor": ["com.todesktop.230313mzl4w4u92"], "windsurf": ["com.exafunction."],
        "perplexity": ["ai.perplexity."], "poe": ["com.quora.poe"], "mistral": ["ai.mistral."],
        "tiktok": ["com.zhiliaoapp."], "netflix": ["com.netflix."], "disney": ["com.disney."], "spotify": ["com.spotify."],
        "x": ["com.atebits.tweetie2", "maccatalyst.com.atebits.tweetie2"], "discord": ["com.hnc.discord"],
        "telegram": ["com.tdesktop.", "ru.keepcoder.", "org.telegram."], "copilot": ["com.github.copilot"],
    ]

    /// Domains match by suffix in the core, for every app: a browser opening one of these
    /// sites is guarded the same as the service's own app. Services that judge, limit or ban
    /// by the address you connect from come first.
    private static let base: [EgressGuardPreset] = [
        // Bundle identifiers as the apps report them (checked against installed copies): ChatGPT
        // reports com.openai.codex; Codex's computer-use helper lives outside it in ~/.codex, and
        // the Codex CLI app can be copied out of it.
        .init(id: "chatgpt", title: "ChatGPT", apps: ["com.openai.chat", "com.openai.codex", "com.openai.atlas",
                                                      "com.openai.codex.cli", "com.openai.sky.cuaservice", "npm:@openai/codex",
                                                      "exe:sluicecodexextension"],
              domains: ["chatgpt.com", "chat.com", "openai.com", "oaistatic.com", "oaiusercontent.com", "sora.com",
                        "openai.org", "chatgpt.org", "oaiusercontent.net", "openaiapi-site.azureedge.net"],
              probe: "https://chatgpt.com/cdn-cgi/trace"),
        // Claude Code ships as its own bundle (`claude.app`, com.anthropic.claude-code); its Datadog
        // telemetry is a companion host, guarded for the CLI right after it reaches Anthropic.
        // Sluice's own Claude and Codex extensions read the signed-in account: the same exit.
        // Claude Duet is its own app now (Claude Duet.app, com.anthropic.aibo.macOS; its widget,
        // artifact host and computer-use helper sit inside it) and signs in with the same Claude
        // account on the same domains: one guard and one exit for both.
        .init(id: "claude", title: "Claude / Duet", apps: ["com.anthropic.claudefordesktop", "com.anthropic.aibo.macos", "com.anthropic.claude-code",
                                                    "npm:@anthropic-ai/claude-code", "exe:sluiceclaudeextension"],
              domains: ["claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com", "claude.site", "clau.de"],
              probe: "https://claude.ai/cdn-cgi/trace"),
        // The Gemini Mac app, and the Code Assist API the Gemini CLI uses with a Google sign-in
        // (the CLI runs as node, so only its domains can guard it). Antigravity belongs here
        // too: it signs in with the same Google account and talks to the same Code Assist API,
        // so a separate guard would put one account behind two exits.
        .init(id: "gemini", title: "Gemini", apps: ["com.google.geminimacos", "npm:@google/gemini-cli", "com.google.antigravity"],
              domains: ["cloudcode-pa.googleapis.com", "antigravity.google", "gemini.google.com", "aistudio.google.com", "generativelanguage.googleapis.com", "notebooklm.google.com",
                        "notebooklm.google", "bard.google.com", "makersuite.google.com", "alkalimakersuite-pa.clients6.google.com",
                        "ai.google.dev", "deepmind.google", "labs.google", "gemini.google"],
              probe: nil),
        .init(id: "grok", title: "Grok", apps: [],
              domains: ["grok.com", "x.ai", "grok.x.com"], probe: nil),
        // Muse shares its account with other Meta products. Meta-owned login, SDK, CDN and
        // short-link hosts belong to the primary guard too: a page's Meta pixel must not
        // reveal the real IP merely because this browser has not visited Muse recently.
        // Installed Muse.app: Info.plist and Meta's signature both report com.meta.endo.
        .init(id: "muse", title: "Meta Muse", apps: ["com.meta.endo"],
              domains: ["muse.ai", "meta.ai", "meta.com", "facebook.com", "facebook.net", "fb.com", "fb.me", "fb.watch",
                        "fbcdn.net", "fbsbx.com", "instagram.com", "cdninstagram.com", "ig.me", "messenger.com",
                        "whatsapp.com", "whatsapp.net", "threads.com", "threads.net", "oculus.com", "oculuscdn.com"], probe: nil),
        .init(id: "copilot", title: "GitHub Copilot", apps: [],
              domains: ["githubcopilot.com", "copilot-proxy.githubusercontent.com", "copilot-telemetry.githubusercontent.com",
                        "origin-tracker.githubusercontent.com"], probe: nil),
        .init(id: "cursor", title: "Cursor", apps: ["com.todesktop.230313mzl4w4u92"],
              domains: ["cursor.com", "cursor.sh", "cursorapi.com", "cursor-cdn.com"], probe: nil),
        .init(id: "windsurf", title: "Windsurf", apps: ["com.exafunction.windsurf"],
              domains: ["windsurf.com", "codeium.com", "codeiumdata.com"], probe: nil),
        .init(id: "perplexity", title: "Perplexity", apps: ["ai.perplexity.mac", "ai.perplexity.comet"],
              domains: ["perplexity.ai", "perplexity.com", "pplx.ai"], probe: "https://www.perplexity.ai/cdn-cgi/trace"),
        .init(id: "poe", title: "Poe", apps: ["com.quora.poe.electron"],
              domains: ["poe.com", "poecdn.net"], probe: "https://poe.com/cdn-cgi/trace"),
        .init(id: "midjourney", title: "Midjourney", apps: [],
              domains: ["midjourney.com"], probe: "https://www.midjourney.com/cdn-cgi/trace"),
        .init(id: "mistral", title: "Mistral", apps: [],
              domains: ["mistral.ai"], probe: nil),
        .init(id: "tiktok", title: "TikTok", apps: [],
              domains: ["tiktok.com", "tiktokv.com", "tiktokcdn.com", "tiktokcdn-us.com", "ttwstatic.com", "byteoversea.com",
                        "ibytedtos.com", "ibyteimg.com", "muscdn.com", "musical.ly"], probe: nil),
        .init(id: "netflix", title: "Netflix", apps: [],
              domains: ["netflix.com", "netflix.net", "nflxvideo.net", "nflximg.net", "nflximg.com", "nflxext.com", "nflxso.net", "fast.com"],
              probe: nil),
        .init(id: "disney", title: "Disney+", apps: [],
              domains: ["disneyplus.com", "disney-plus.net", "dssott.com", "bamgrid.com", "disneystreaming.com", "disneynow.com"],
              probe: nil),
        .init(id: "spotify", title: "Spotify", apps: ["com.spotify.client"],
              domains: ["spotify.com", "scdn.co", "spotifycdn.com", "spotify.design", "spotilocal.com"], probe: nil),
        .init(id: "x", title: "X", apps: [],
              domains: ["x.com", "twitter.com", "twimg.com", "t.co", "twttr.com"], probe: nil),
        .init(id: "discord", title: "Discord", apps: ["com.hnc.discord"],
              domains: ["discord.com", "discord.gg", "discordapp.com", "discordapp.net", "discord.media", "discordcdn.com"],
              probe: nil),
        // Telegram talks to its data centres by IP address, so only the app match guards it:
        // Telegram Desktop (com.tdesktop.Telegram) and the Mac App Store Telegram (ru.keepcoder.Telegram).
        .init(id: "telegram", title: "Telegram", apps: ["com.tdesktop.telegram", "ru.keepcoder.telegram", "org.telegram.desktop"],
              domains: ["telegram.org", "t.me", "telegram.me", "telesco.pe", "telegram-cdn.org", "tdesktop.com", "telegra.ph"], probe: nil),
        // Safari and Mail load web content in WebKit's shared network process: guarding it
        // covers tracking pixels, remote images and links in mail. IMAP and SMTP stay out.
        .init(id: "mail", title: "邮件与 Safari 网页内容",
              apps: ["com.apple.webkit.networking", "com.microsoft.outlook", "org.mozilla.thunderbird"], domains: [],
              probe: nil, ports: [80, 443]),
    ]

    /// Apps of the preset the entry does not guard yet (a guard made before the preset learned them).
    func missingApps(in entry: EgressGuardSettings.Entry) -> [String] {
        apps.filter { app in !entry.apps.contains { $0.caseInsensitiveCompare(app) == .orderedSame } }
    }

    /// Recommended domains the entry does not cover yet (for a guard made from an older preset).
    func missingDomains(in entry: EgressGuardSettings.Entry) -> [String] {
        domains.filter { domain in !entry.domains.contains { $0 == domain || domain.hasSuffix("." + $0) } }
    }

    func entry(policy: String, expect: [String]) -> EgressGuardSettings.Entry {
        .init(name: id, apps: apps, domains: domains, policy: policy, expect: expect, probe: probe, ports: ports, companions: companions, ips: ips, teams: teams)
    }

    /// Team IDs the entry does not carry yet.
    func missingTeams(in entry: EgressGuardSettings.Entry) -> [String] { teams.filter { !entry.teams.contains($0) } }

    /// Address ranges the entry does not carry yet.
    func missingIPs(in entry: EgressGuardSettings.Entry) -> [String] { ips.filter { !entry.ips.contains($0) } }

    /// Companion hosts the entry does not carry yet.
    func missingCompanions(in entry: EgressGuardSettings.Entry) -> [String] {
        entry.domains.isEmpty ? [] : companions.filter { !entry.companions.contains($0) }
    }

    /// The first of its apps installed here, for the icon (Safari stands for WebKit).
    @MainActor var applicationURL: URL? {
        (apps.map { $0 == "com.apple.webkit.networking" ? "com.apple.mail" : $0 })
            .lazy.compactMap { AppLookup.url(for: $0) }.first
    }
}

/// Which request the panel should select: its recent-request id, and the host to search
/// for if that record has already rolled out of the list.
struct RequestFocus: Equatable {
    let requestID: Int?
    /// Searched for when the record is not in the list (a host, or a rule's match key).
    let host: String
    /// Only refused or failed requests (the activity page's failing targets).
    var failedOnly = false
    /// The requests one rule decided (`TYPE,value` as the rules page keys it), instead of a host.
    var rule: String? = nil
    var rowID: String? { requestID.map { "recent:\($0)" } }
}
