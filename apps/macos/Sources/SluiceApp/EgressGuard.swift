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

/// `GET /v1/guard`.
struct GuardStatus: Decodable, Equatable {
    struct Node: Decodable, Equatable, Identifiable {
        let node: String
        let state: String?
        let allowed: Bool
        let ips: [String]
        let checkedMs: Int64?
        let error: String?
        /// The node's server has both an IPv4 and an IPv6 address and left over the one not
        /// allowed (or over both): `exit-family` or allowing the other address settles it.
        var dualStack = false
        var checking = false
        var udpCapability: String? = nil
        var udpExit: GuardUDPExit? = nil
        var id: String { node }
        enum CodingKeys: String, CodingKey { case node, state, allowed, ips, error, checking, checkedMs = "checked_ms", dualStack = "dual_stack", udpCapability = "udp_capability", udpExit = "udp_exit" }
        init(node: String, state: String?, allowed: Bool, ips: [String], checkedMs: Int64?, error: String?, dualStack: Bool = false) {
            self.node = node; self.state = state; self.allowed = allowed; self.ips = ips; self.checkedMs = checkedMs; self.error = error; self.dualStack = dualStack
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            node = try c.decode(String.self, forKey: .node); state = try c.decodeIfPresent(String.self, forKey: .state)
            allowed = try c.decode(Bool.self, forKey: .allowed); ips = try c.decode([String].self, forKey: .ips)
            checkedMs = try c.decodeIfPresent(Int64.self, forKey: .checkedMs); error = try c.decodeIfPresent(String.self, forKey: .error)
            dualStack = try c.decodeIfPresent(Bool.self, forKey: .dualStack) ?? false
            checking = try c.decodeIfPresent(Bool.self, forKey: .checking) ?? false
            udpCapability = try c.decodeIfPresent(String.self, forKey: .udpCapability)
            udpExit = try c.decodeIfPresent(GuardUDPExit.self, forKey: .udpExit)
        }
    }
    /// One refused request (newest first in `Guard.recent`).
    struct Block: Decodable, Equatable, Identifiable {
        let timeMs: Int64
        let target: String
        let node: String?
        let ips: [String]
        let reason: String
        /// The app that made the request (name and executable path), when the core knew it.
        var process: String? = nil
        var processPath: String? = nil
        var pid: Int? = nil
        var network: String? = nil
        /// Refused only because the node's exit had not been checked yet (`Router::guard_reason`).
        var waitedForCheck: Bool { reason.hasSuffix("is not checked yet") }
        /// Connectivity failures can be folded while offline; IP/policy refusals
        /// must stay visible even during an outage. This never changes enforcement.
        var heldForConnectivity: Bool {
            waitedForCheck || reason.hasPrefix("could not check the exit of ")
                || (reason.hasPrefix("the check of ") && reason.hasSuffix(" expired"))
        }
        /// The refused request's id in the recent requests, once the core logged it.
        var requestID: Int? = nil
        var id: String { "\(timeMs)|\(target)|\(node ?? "")|\(process ?? "")" }
        enum CodingKeys: String, CodingKey {
            case target, node, ips, reason, process, pid, network, timeMs = "time_ms", processPath = "process_path", requestID = "request_id"
        }
        var date: Date { Date(timeIntervalSince1970: Double(timeMs) / 1000) }

        var time: String { DisplayFormat.timestamp(date) }
        var host: String { RequestFacts.split(target).host }
        /// The app bundle around the process, for its name and icon.
        var appURL: URL? {
            guard let path = processPath, let end = path.range(of: ".app/") else { return nil }
            return URL(fileURLWithPath: String(path[..<end.lowerBound]) + ".app")
        }
        var appName: String? {
            if let url = appURL { return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "") }
            return process
        }
        /// Same request, same node, same reason, same app: shown once with a count.
        var groupKey: String { [target, node ?? "", reason, process ?? ""].joined(separator: "|") }
        /// A few words for a refusal with no exit to show.
        var short: String {
            if reason.hasPrefix("guarded UDP") { return "UDP 已拦截" }
            if reason.hasPrefix("guarded ICMP") { return "ICMP 已拦截" }
            if reason.hasPrefix("guarded IPv6") { return "IPv6 已拦截" }
            if reason.contains("sends it directly") { return "规则直连" }
            if reason.contains("not checked yet") { return "未检测" }
            if reason.hasPrefix("could not check") { return "检测失败" }
            return "已拦截"
        }
    }
    struct Guard: Decodable, Equatable, Identifiable {
        let name: String
        let policy: String
        let expect: [String]
        /// Refusals of an exit that was checked and wrong (or a blocked protocol).
        let blocked: UInt64
        /// Requests held back only because the exit could not be verified (`held`, newer cores).
        var held: UInt64 = 0
        let nodes: [Node]
        var recent: [Block] = []
        /// `exit-family`: "ipv4", "ipv6" or "any".
        var exitFamily = "any"
        var id: String { name }
        /// Every request the guard refused since the core started: exits checked and wrong
        /// (`blocked`) and requests held back because the exit could not be verified (`held`).
        /// To the user both were refused; every page counts this one figure (6.9 同源).
        var refusals: UInt64 { ByteCount.adding(blocked, held) }
        enum CodingKeys: String, CodingKey { case name, policy, expect, blocked, held, nodes, recent, exitFamily = "exit_family" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name); policy = try c.decode(String.self, forKey: .policy)
            expect = try c.decode([String].self, forKey: .expect); blocked = try c.decode(UInt64.self, forKey: .blocked)
            held = try c.decodeIfPresent(UInt64.self, forKey: .held) ?? 0
            nodes = try c.decode([Node].self, forKey: .nodes); recent = try c.decodeIfPresent([Block].self, forKey: .recent) ?? []
            exitFamily = try c.decodeIfPresent(String.self, forKey: .exitFamily) ?? "any"
        }
    }
    let strict: Bool
    let recheck: Int
    let real: [String]
    let guards: [Guard]
    /// Programs that reached a guard's domains without being one of its apps (`suspects`).
    var suspects: [Suspect]? = nil
    var privacy: GuardPrivacyStatus? = nil
    /// The sweep of every socket on this Mac (`monitor`).
    var monitor: Monitor? = nil

    struct Monitor: Decodable, Equatable {
        /// A socket that reached the internet without Sluice.
        struct Bypass: Decodable, Equatable, Identifiable {
            /// The guard it leaks for; nil for a program no guard is about.
            let `guard`: String?
            let process: String
            let path: String?
            let pid: Int
            let remote: String
            let network: String
            let firstMs: UInt64
            let lastMs: UInt64
            let count: UInt64
            var id: String { "\(`guard` ?? "")|\(path ?? process)|\(remote)" }
            /// The app's own name where there is one.
            @MainActor var displayName: String {
                if let path, let bundle = GuardableApp.bundleID(forExecutable: path), let url = AppLookup.url(for: bundle) { return AppNames.appName(at: url) }
                return process
            }
            enum CodingKeys: String, CodingKey {
                case `guard`, process, path, pid, remote, network, count, firstMs = "first_ms", lastMs = "last_ms"
            }
        }
        /// A connection Sluice carried that the audit found not following the guard, and closed.
        struct Violation: Decodable, Equatable, Identifiable {
            let `guard`: String
            /// `unguarded`, `direct` or `exit`.
            let kind: String
            /// `domain`, `address`, `app`, `suspect`, `companion` or `guard`.
            let why: String
            let target: String
            let process: String?
            let path: String?
            let outbound: String
            let timeMs: UInt64
            var id: String { "\(`guard`)|\(target)|\(timeMs)|\(kind)" }
            var kindText: String {
                switch kind {
                case "unguarded": L("应受守护的连接未经守护")
                case "direct": L("受守护连接直连")
                default: L("受守护连接经过出口不匹配的节点")
                }
            }
            enum CodingKeys: String, CodingKey { case `guard`, kind, why, target, process, path, outbound, timeMs = "time_ms" }
        }
        let sweeps: UInt64
        let seesAll: Bool
        let leaks: [Bypass]
        let others: [Bypass]
        /// Carried connections checked by the audit, in all and at the last check.
        var audited: UInt64? = nil
        var carried: Int? = nil
        var violationTotal: UInt64? = nil
        var violations: [Violation]? = nil
        /// Programs with sockets the last sweep saw; 1 or less means it sees none but its own.
        var processes: Int? = nil
        /// The core's last view came from the app (`GuardFlowFeed`).
        var fed: Bool? = nil
        /// Programs the core's own sweep saw (not the app's list): 1 or less means it is blind.
        var ownProcesses: Int? = nil
        /// The sweep could see other programs at all (not in a sandbox that hides them).
        var seesOthers: Bool { (processes ?? 2) > 1 }

        /// The whole-Mac monitor in one reading (word, verdict, detail): one sentence that never
        /// contradicts the word. Blind to other programs, it is not in effect and claims no
        /// absence (VM round 14: “无程序绕过 Sluice（无法查看其他程序…）” beside a green 未发现泄漏).
        func reading(leaks: Int, recentViolations: Int) -> (word: String, verdict: Verdict, detail: String) {
            let checked = L("每 4 秒复核 \(carried ?? 0) 条连接，断开 \(violationTotal ?? 0) 条")
            if leaks > 0 {
                return (L("\(leaks) 处泄漏"), .problem, checked)
            }
            guard seesOthers else {
                return (L("监测未生效"), .attention, checked + L("，") + L("无法查看其他程序"))
            }
            let bypass = others.isEmpty ? L("无程序绕过 Sluice") : L("\(others.count) 个无关程序未经 Sluice")
            let detail = checked + L("，") + bypass + (seesAll ? "" : L("（仅当前用户的程序）"))
            if recentViolations > 0 { return (L("已断开 \(recentViolations) 条"), .attention, detail) }
            return (L("未发现泄漏"), .ok, detail)
        }
        enum CodingKeys: String, CodingKey {
            case sweeps, leaks, others, audited, carried, violations, processes, fed, seesAll = "sees_all", violationTotal = "violation_total", ownProcesses = "own_processes"
        }
    }

    /// A program caught using a guarded service; guarded as the service's until confirmed or dismissed.
    struct Suspect: Decodable, Equatable, Identifiable {
        let key: String
        /// The guard whose domains it reached.
        let `guard`: String
        /// How `apps=` names it: a bundle, `npm:`/`script:`, or `exe:<name>`.
        let app: String
        let process: String
        let path: String
        let bundle: String?
        let team: String?
        let script: String?
        var id: String { key }
        /// The app's own name where there is one.
        @MainActor var displayName: String {
            if let bundle, let url = AppLookup.url(for: bundle) { return AppNames.appName(at: url) }
            if let script { return script.replacingOccurrences(of: "npm:", with: "").replacingOccurrences(of: "script:", with: "") }
            return process
        }
    }

    /// All guards' refusals (`Guard.refusals`) and, of them, the ones held for an unverified exit.
    var totalRefusals: UInt64 { guards.reduce(0) { ByteCount.adding($0, $1.refusals) } }
    var totalHeld: UInt64 { guards.reduce(0) { ByteCount.adding($0, $1.held) } }

    /// Where the detail is shown, the part of the refusals held for an unverified exit
    /// (“其中 3 次因出口未验证而暂停”); nil when none was.
    /// `total`: the refusals the line sits under. All of them held, the number is already said
    /// beside it (“共 191 次 · 其中 191 次…” said it twice, user 12-17).
    static func heldDetail(_ held: UInt64, total: UInt64? = nil) -> String? {
        guard held > 0 else { return nil }
        if let total, held >= total { return L("均因出口未验证而暂停") }
        return String(format: L("其中 %@ 次因出口未验证而暂停"), DisplayFormat.count(Int(clamping: held)))
    }

    func status(of name: String) -> Guard? { guards.first { $0.name == name } }
}

extension GuardStatus.Node {
    /// What the state means, for people.
    var stateText: String {
        if checking { return L("检测中") }   // the guard state's word for a running check
        if let dual = dualStackExit { return dual.state }
        return switch state {
        // The guard state's words (`GuardNodeVerdict.short`): one word per state on every page;
        // unstable and leak keep their own, more exact, words in the node rows.
        case "verified": allowed ? L("已核实") : L("待重新验证")
        case "mismatch": L("出口不符")
        case "unstable": L("出口不固定")
        case "leak": L("出口为本机公网 IP")
        case "failed": L("检测失败")
        default: L("检测中")
        }
    }
    var isProblem: Bool { EgressGuardState.problemStates.contains(state ?? "") }

    /// The node's verdict, for every page that shows a guarded exit (`GuardNodeVerdict`).
    var verdict: GuardNodeVerdict {
        let kind: GuardNodeVerdict.Kind = checking ? .checking
            : isProblem ? .mismatch
            : state == "verified" ? (allowed ? .passed : .recheck)
            : state == "failed" ? .failed
            : .unchecked
        return GuardNodeVerdict(kind: kind, word: stateText)
    }

    /// A node whose server has both an IPv4 and an IPv6 address and left over the one not
    /// allowed: what to say, and the two ways out (`DualStackExit`). Nil for any other state.
    var dualStackExit: DualStackExit? { dualStack ? DualStackExit(ips: ips) : nil }
}

/// One guarded node's check, read once (`docs/design-system.md` 6.9 同源): the guard page's node
/// rows, the activity page's exit card, its help and the exit inspector all read it, so a node
/// whose check expired (“待重新验证”) is never “出口不符” on one page and neutral on another.
struct GuardNodeVerdict: Equatable {
    enum Kind: Equatable {
        case unchecked, checking
        /// Checked and allowed: guarded requests go out.
        case passed
        /// Checked once but due again (`verified` and not allowed): not a wrong exit.
        case recheck
        /// Checked and wrong (`mismatch`, `unstable`, `leak`): guarded requests are refused.
        case mismatch
        /// The check itself failed: no address was read, so nothing says the exit is wrong.
        case failed
    }
    let kind: Kind
    /// The guard page's words for the state (`GuardStatus.Node.stateText`).
    let word: String

    /// The judgement and so the colour (6.4): a wrong exit is a problem, a check that could not
    /// run needs attention, the rest are not exceptions.
    var verdict: Verdict {
        switch kind {
        case .mismatch: .problem
        case .failed: .attention
        case .passed: .ok
        case .unchecked, .checking, .recheck: .neutral
        }
    }
    var isMismatch: Bool { kind == .mismatch }
    /// The word's colour where it is written out: only an exception is coloured (6.4).
    var ink: Color { verdict == .problem || verdict == .attention ? verdict.color : DS.ink2 }

    /// The activity page's short tag words (7.4: 守护 · 已核实 / 出口不符 / 检测失败 / 检测中).
    var short: String {
        switch kind {
        case .passed: L("已核实")
        case .mismatch: L("出口不符")
        case .failed: L("检测失败")
        case .recheck: L("待重新验证")
        case .unchecked, .checking: L("检测中")
        }
    }

    /// What it means for the guarded requests, for help text and the inspector.
    var consequence: String {
        switch kind {
        case .passed: L("出口已通过出口守护核实")
        case .mismatch: L("出口不在允许范围内：经此出口的守护请求将被拦截")
        case .failed: L("出口守护未能检测此出口，守护的请求暂不放行")
        case .recheck: L("出口检测已过期，待重新验证")
        case .unchecked, .checking: L("出口守护正在检测此出口")
        }
    }
}

/// The words and fixes for a dual-stack node (`GuardStatus.Node.dualStackExit`).
struct DualStackExit: Equatable {
    let ips: [String]
    var v4: [String] { ips.filter { !$0.contains(":") } }
    var v6: [String] { ips.filter { $0.contains(":") } }
    /// The family it left over, when it kept to one.
    var seen: String? { v4.isEmpty ? "IPv6" : v6.isEmpty ? "IPv4" : nil }
    /// The family the guard should keep to: the other one, or IPv4 when it switched.
    var wanted: String { seen == "IPv4" ? "ipv6" : "ipv4" }
    var state: String { seen.map { L("以 \($0) 出站") } ?? L("出站 IP 版本不固定") }
    func title(_ node: String) -> String {
        seen.map { L("\(subscriptionNodeLabel(node)) 以 \($0) 出站") } ?? L("\(subscriptionNodeLabel(node)) 出站 IP 版本不固定")
    }
    /// The addresses masked while 出口 IP is hidden (`PrivacyDisplay`).
    func detail(_ privacy: PrivacyDisplay) -> String {
        let exits = ips.map(privacy.exitIP).joined(separator: "、")
        return L("该节点为双栈（同时具备 IPv4 与 IPv6 出口），连接目标服务时使用 \(exits)，不在允许的出口内，请求已拦截。本机地址未暴露")
    }
    /// The address to allow instead, as a range: the exit it used in the other family.
    var other: String? { (seen == "IPv6" ? v6.first.map { "\($0)/128" } : seen == "IPv4" ? v4.first.map { "\($0)/32" } : nil) }
    var forceLabel: String { wanted == "ipv6" ? L("改为仅 IPv6") : L("改为仅 IPv4") }
    var allowLabel: String? { seen.map { _ in L("加入允许的出口") } }
}

/// A guard's apps as people know them: the apps installed here (one row each, with the parts
/// inside them that are guarded with them, such as Claude's computer use), the tools named by
/// the script or program they run (`npm:`, `script:`, `exe:`, matched whenever they run), and
/// the bundle identifiers not installed here (a preset lists every edition of an app).
struct GuardApps {
    struct App: Identifiable { let id: String; let name: String; let url: URL?; var parts: [String] = [] }
    struct Tool: Identifiable { let id: String; let name: String; let how: String }
    let installed: [App]
    let tools: [Tool]
    let missing: [String]
    /// Everything matched, for counts.
    var count: Int { installed.count + tools.count }

    /// Names for identifiers whose own name says little (`claude.app`) or that have no bundle.
    static let names: [String: String] = [
        "com.anthropic.claudefordesktop": "Claude",
        "com.anthropic.aibo.macos": "Claude Duet",
        "com.anthropic.claude-code": "Claude Code（命令行）",
        "npm:@anthropic-ai/claude-code": "Claude Code（npm 安装）",
        "exe:sluiceclaudeextension": "Sluice 的 Claude 扩展（账号与额度）",
        "com.openai.codex.cli": "Codex CLI",
        "com.openai.sky.cuaservice": "Codex 电脑操作",
        "npm:@openai/codex": "Codex CLI（npm 安装）",
        "exe:sluicecodexextension": "Sluice 的 Codex 扩展（账号与额度）",
        "com.openai.atlas": "ChatGPT Atlas",
        "npm:@google/gemini-cli": "Gemini CLI（npm 安装）",
        "com.google.antigravity": "Antigravity",
    ]

    /// What the programs inside an app's `Contents/Helpers` do, where the file name says little.
    static let helperNames: [String: String] = [
        "app-cu-helper": "电脑操作", "chrome-native-host": "浏览器连接（Claude in Chrome）", "claude-ssh-askpass": "SSH 登录",
        "Claude iOS Sim": "iOS 模拟器", "permission-fixer": "权限修复", "disclaimer": "启动器",
    ]

    /// The Team ID's vendor, for “every program signed by …”.
    static let teamVendors: [String: String] = ["Q6L2SF6YDW": "Anthropic", "2DC432GLL2": "OpenAI", "C67CF9S4VU": "Telegram"]

    @MainActor init(_ ids: [String]) {
        var installed: [App] = [], tools: [Tool] = [], missing: [String] = [], seen = Set<String>()
        for id in ids {
            if id == "com.apple.webkit.networking" {
                installed.append(App(id: id, name: L("Safari 与邮件的网页内容"), url: AppLookup.url(for: "com.apple.Safari")))
                continue
            }
            if let tool = Self.tool(id) { tools.append(tool); continue }
            guard let url = AppLookup.url(for: id) else { missing.append(id); continue }
            // Two identifiers can name one installed app; list it once.
            guard seen.insert(url.path).inserted else { continue }
            let name = Self.names[id] ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            installed.append(App(id: id, name: L(name), url: url, parts: Self.parts(of: url)))
        }
        self.installed = installed; self.tools = tools; self.missing = missing
    }

    /// A tool named by what it runs, with how it is recognised.
    static func tool(_ id: String) -> Tool? {
        for (prefix, how) in [("npm:", "按运行的 npm 包识别"), ("script:", "按运行的脚本识别"), ("exe:", "按程序名识别")] where id.hasPrefix(prefix) {
            return Tool(id: id, name: L(names[id] ?? String(id.dropFirst(prefix.count))), how: L(how))
        }
        return nil
    }

    /// The helper programs inside an app, guarded with it (the core matches by the outermost app).
    static func parts(of app: URL) -> [String] {
        let folder = app.appendingPathComponent("Contents/Helpers")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return items.filter { !$0.hasPrefix(".") }.sorted().map { item in
            let base = item.hasSuffix(".app") ? String(item.dropLast(4)) : item
            return L(helperNames[base] ?? base)
        }
    }
}

/// `POST /v1/guard/exits`: one node's exit.
struct NodeExit: Decodable {
    let node: String
    /// As the guard's check sees it, the node picking the family.
    let ip: String?
    let error: String?
    /// Each family on its own (nil with an error: the node has no such exit, or it failed).
    var v4: String? = nil
    var v6: String? = nil
    var v4Error: String? = nil
    var v6Error: String? = nil
    enum CodingKeys: String, CodingKey { case node, ip, error, v4, v6, v4Error = "v4_error", v6Error = "v6_error" }
    /// The server has both addresses and they differ from what the check sees in one of them.
    var dualStack: Bool { v4 != nil && v6 != nil }
}

extension APIClient {
    /// The exit IP of every node `policy` leads to (a group, or one node).
    func measureExits(policy: String, guard name: String? = nil) async throws -> [NodeExit] {
        struct Answer: Decodable { let exits: [NodeExit] }
        let escape = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        let path = "/v1/guard/exits?policy=" + escape(policy) + (name.map { "&guard=" + escape($0) } ?? "")
        return try JSONDecoder().decode(Answer.self, from: await requestData("POST", path, timeout: 180)).exits
    }

    func guardStatus() async throws -> GuardStatus {
        try JSONDecoder().decode(GuardStatus.self, from: await requestData("GET", "/v1/guard"))
    }

    func checkGuard(name: String?) async throws -> GuardStatus {
        let path = "/v1/guard/check" + (name.map { "?name=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) } ?? "")
        return try JSONDecoder().decode(GuardStatus.self, from: await requestData("POST", path, timeout: 180))
    }
}

/// When the pf kill switch goes on or off. Only the user lifts it: a failed start, a
/// rolled-back switch or a core that exited is never a reason to let guarded traffic out.
enum KillSwitchPolicy {
    enum Step: Equatable { case engage, engageFailClosed, release, keep }

    /// IPv6 protection also needs the system's complete routing scope while IPv6 settings
    /// are absent or being replaced. It does not depend on having a named guard.
    static func networkExtensionIncludesAll(blockIPv6Bypass: Bool, strict: Bool, killSwitch: Bool, hasGuards: Bool) -> Bool {
        blockIPv6Bypass || (strict && killSwitch && hasGuards)
    }

    static func keepOnQuit(installingUpdate: Bool, userChoice: Bool?) -> Bool {
        installingUpdate || (userChoice ?? true)
    }

    /// `armed`: strict mode with the kill switch chosen on the guard page. `wanted`: armed and
    /// the profile asks for enhanced mode. `carrying`: a helper core is running.
    static func afterSettingsChange(armed: Bool, wanted: Bool, carrying: Bool) -> Step {
        if wanted && carrying { return .engage }
        return armed ? .keep : .release
    }

    /// After a proxy-mode or profile switch. One that took effect is the user's choice; one
    /// that failed while turning enhanced mode on holds traffic back instead.
    static func afterSwitch(to target: TakeoverMode, succeeded: Bool, armed: Bool, wanted: Bool, carrying: Bool) -> Step {
        if succeeded { return wanted && carrying ? .engage : .release }
        if target == .enhanced && armed { return .engageFailClosed }
        return afterSettingsChange(armed: armed, wanted: wanted, carrying: carrying)
    }
}

extension HelperClient {
    static func setKillSwitch(enabled: Bool, tunnelSource: String) async throws {
        let error: String? = try await awaitReplyFromHelper(timeout: 20) { p, done in
            p.setKillSwitch(enabled: enabled, tunnelSource: tunnelSource, reply: done)
        }
        if let error { throw APIError(message: error) }
    }

    static func killSwitchStatus() async throws -> Bool {
        try await awaitReplyFromHelper(timeout: 5) { p, done in p.killSwitchStatus(reply: done) }
    }
}

/// Live guard state for the views: the core's report and the kill switch.
@MainActor final class EgressGuardState: ObservableObject {
    /// Node states that mean something is wrong; only leaving one of them is a recovery.
    nonisolated static let problemStates: Set<String> = ["mismatch", "unstable", "leak"]
    /// Guard nodes ("guard/node") last seen in a problem state, until they verify again.
    private var troubled = Set<String>()
    static let shared = EgressGuardState()
    @Published var status: GuardStatus?
    @Published var statusError: String?
    @Published var checking = false
    /// The pending recheck after a network change.
    var networkRecheck: Task<Void, Never>?
    /// The helper's pf kill switch is on (helper backend).
    @Published var killSwitchOn = false
    @Published var killSwitchError: String?
    /// The kill switch stayed off because this proxy app is running.
    @Published var killSwitchConflict: String?
    /// Results already announced, so each change is reported once.
    private(set) var announced: [String: String] = [:]
    private var refreshRevision = UUID()
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func refresh(fetch: () async throws -> GuardStatus, isCurrent: () -> Bool) async {
        let revision = UUID()
        refreshRevision = revision
        do {
            let fresh = try await fetch()
            guard !Task.isCancelled, revision == refreshRevision, isCurrent() else { return }
            receive(fresh)
        } catch {
            guard !Task.isCancelled, revision == refreshRevision, isCurrent() else { return }
            statusError = error.localizedDescription
        }
    }
    weak var core: Core?
    /// A leak is being answered (`Core.lockDown`).
    var lockingDown = false
    static let dismissedKey = "guard.dismissedSuspects"

    /// Suspects the person has not dismissed.
    var suspects: [GuardStatus.Suspect] {
        let dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        return (status?.suspects ?? []).filter { !dismissed.contains($0.key) }
    }

    /// What was just confirmed, shown on the page for a few seconds.
    @Published var confirmation: String?
    private var confirmationTask: Task<Void, Never>?

    /// A suspect answered (added, or ignored): off the page at once, before the core reports
    /// again; an addition is confirmed on the page.
    func settle(_ suspect: GuardStatus.Suspect, confirmation: String?) {
        status?.suspects?.removeAll { $0.key == suspect.key }
        guard let confirmation else { return }
        self.confirmation = confirmation
        confirmationTask?.cancel()
        confirmationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.confirmation = nil
        }
    }

    /// Leaks already seen when the page was last checked again (`Core.refreshGuardFully`).
    var leaksAcknowledgedMs: UInt64 = 0

    /// Forgets what was announced, so a check announces what still holds, once.
    func resetAnnouncements() { announced = [:] }

    /// Leaks seen in the last ten minutes and not before the last full check, newest first.
    var recentLeaks: [GuardStatus.Monitor.Bypass] {
        let since = max(leaksAcknowledgedMs, UInt64(max(0, Date().timeIntervalSince1970 - 600) * 1000))
        return (status?.monitor?.leaks ?? []).filter { $0.lastMs >= since && left($0) }.sorted { $0.lastMs > $1.lastMs }
    }

    /// Whether a bypass the core found can have left this Mac. TCP is reported only once the peer
    /// answered (`process::tcp_reached_peer`), so it did. UDP has no handshake: while the kill
    /// switch is on, pf drops every datagram outside the tunnel, so a connected UDP socket then
    /// shows an attempt, not a leak.
    func left(_ bypass: GuardStatus.Monitor.Bypass) -> Bool {
        !(killSwitchOn && bypass.network.lowercased() == "udp")
    }

    func receive(_ status: GuardStatus) {
        self.status = status; statusError = nil
        let nodeKeys = Set(status.guards.flatMap { g in g.nodes.map { "\(g.name)/\($0.node)" } })
        let currentKeys = nodeKeys.union((status.monitor?.violations ?? []).map { "audit/" + $0.id })
            .union((status.monitor?.leaks ?? []).map { "leak/" + $0.id })
            .union((status.suspects ?? []).map { "suspect/" + $0.key })
        announced = announced.filter { currentKeys.contains($0.key) }
        troubled.formIntersection(nodeKeys)
        for violation in status.monitor?.violations ?? [] {
            guard announced["audit/" + violation.id] == nil else { continue }
            announced["audit/" + violation.id] = violation.guard
            let title = EgressGuardSettings.Entry(name: violation.guard).title
            core?.appendLog(level: "WARN", message: "egress guard audit closed \(violation.target) via \(violation.outbound): \(violation.kind) (\(violation.why))")
            AppEvents.shared.post(NoticeCatalog.guardViolation(guard: title, target: violation.target, kind: violation.kindText))
        }
        for leak in status.monitor?.leaks ?? [] where left(leak) {
            guard let name = leak.guard, announced["leak/" + leak.id] == nil else { continue }
            announced["leak/" + leak.id] = name
            // Strict mode promises no leak: the first one turns on whatever was missing.
            if let core, core.guardSettings.strict { Task { await core.lockDown(after: leak) } }
            let title = EgressGuardSettings.Entry(name: name).title
            let enhanced = core?.summary.enhancedMode ?? false
            AppEvents.shared.post(NoticeCatalog.guardLeak(app: leak.displayName, guard: title, remote: leak.remote, enhanced: enhanced,
                                                          key: "\(name).\(leak.path ?? leak.process)"),
                                  action: enhanced ? nil : AppEventAction(title: L("开启增强模式")) { [weak self] in Task { _ = await self?.core?.setEnhancedMode(true) } })
        }
        let dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        for suspect in status.suspects ?? [] {
            // Dismissed before (the core forgets on reload): tell it again.
            if dismissed.contains(suspect.key) { Task { await core?.dismissSuspect(suspect, remember: false) }; continue }
            guard announced["suspect/" + suspect.key] == nil else { continue }
            announced["suspect/" + suspect.key] = suspect.guard
            let title = EgressGuardSettings.Entry(name: suspect.guard).title
            core?.appendLog(level: "APP", message: "egress guard: \(suspect.path) reached \(suspect.guard) without being guarded; guarding it until confirmed")
            AppEvents.shared.post(NoticeCatalog.guardSuspect(app: suspect.displayName, guard: title, key: suspect.key),
                                  action: AppEventAction(title: L("加入守护")) { [weak self] in Task { _ = await self?.core?.confirmSuspect(suspect) } })
        }
        for g in status.guards {
            for node in g.nodes {
                let key = "\(g.name)/\(node.node)", state = node.state ?? ""
                guard announced[key] != state else { continue }
                announced[key] = state
                let title = EgressGuardSettings.Entry(name: g.name).title
                // The events keep the real addresses; the list masks them as drawn (`PrivacyDisplay.redact`).
                let exits = node.ips.joined(separator: ", ")
                if node.isProblem, let dual = node.dualStackExit {
                    troubled.insert(key)
                    let guardName = g.name
                    AppEvents.shared.post(NoticeCatalog.guardExitFamily(guard: title, title: L("\(dual.title(node.node))，请求已拦截"), detail: dual.detail(PrivacyDisplay())),
                                          action: AppEventAction(title: dual.forceLabel) { [weak self] in
                                              Task { await self?.core?.forceExitFamily(guard: guardName, family: dual.wanted) }
                                          })
                } else if node.isProblem {
                    troubled.insert(key)
                    AppEvents.shared.post(NoticeCatalog.guardExitBlocked(guard: title, node: subscriptionNodeLabel(node.node),
                                                                         state: "\(node.stateText) \(exits)", leak: state == "leak"))
                } else if state == "verified", troubled.remove(key) != nil {
                    // Only after a problem: a check that starts over (a restart, a reload, a new
                    // network) passes through no state at all and is not a recovery.
                    AppEvents.shared.post(NoticeCatalog.guardExitRestored(guard: title, node: "\(subscriptionNodeLabel(node.node))：\(exits)"))
                }
            }
        }
    }
}

/// An app people may want to guard: a regular app running now.
struct GuardableApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let path: String
    var id: String { bundleID }

    @MainActor static func running() -> [GuardableApp] {
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> GuardableApp? in
            // A helper running on its own (Claude Helper, a renderer) is listed as the app it
            // belongs to, which is what the core guards.
            guard app.activationPolicy == .regular, let url = app.bundleURL,
                  let outer = outermostApp(url), let id = bundleID(ofApp: outer) ?? app.bundleIdentifier?.lowercased(),
                  id != own?.lowercased(), seen.insert(id).inserted else { return nil }
            return GuardableApp(bundleID: id, name: AppNames.appName(at: outer), path: outer.path)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The one rule for which app something is, everywhere on the app side, as the core judges
    /// a connection: the outermost `.app` on its path. Claude Helper.app inside Claude.app is
    /// Claude; a helper's own identifier never names a guarded app.
    static func outermostApp(_ url: URL) -> URL? {
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard let end = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(fileURLWithPath: parts[...end].joined(separator: "/"))
    }

    static func bundleID(ofApp url: URL) -> String? { Bundle(url: url)?.bundleIdentifier?.lowercased() }

    /// The bundle identifier of the outermost `.app` around an executable path.
    static func bundleID(forExecutable path: String) -> String? {
        outermostApp(URL(fileURLWithPath: path)).flatMap(bundleID(ofApp:))
    }

    /// A config name from a bundle identifier: `com.google.Chrome` → `chrome`.
    static func entryName(for bundleID: String, existing: Set<String>) -> String {
        let base = String((bundleID.split(separator: ".").last ?? "app").lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(24))
        var name = base.isEmpty ? "app" : base, n = 2
        while existing.contains(name) { name = "\(base)-\(n)"; n += 1 }
        return name
    }
}

extension Core {
    /// Parsed once per version of the config file: pages, the palette and the desktop card read
    /// it on every render, which must not mean a disk read and a parse each time.
    var guardSettings: EgressGuardSettings {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = GuardSettingsCache.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                             size: (attributes?[.size] as? NSNumber)?.intValue)
        if let cached = GuardSettingsCache.value, GuardSettingsCache.stamp == stamp, stamp.modified != nil { return cached }
        let settings = EgressGuardSettings(readConfig())
        GuardSettingsCache.stamp = stamp
        GuardSettingsCache.value = settings
        return settings
    }

    /// Guards a request can be handed to, for its menu: (name, title).
    var guardMenuTargets: [RequestGuardTarget] { guardSettings.entries.map { RequestGuardTarget(name: $0.name, title: $0.title) } }

    /// "加入出口守护": adds a request's host, or its app, to a guard.
    func handToGuard(_ intent: RequestIntent) {
        Task {
            let error: String?
            switch intent {
            case .guardHost(let host, let name):
                error = await updateGuard { s in
                    guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].domains.contains(host.lowercased()) else { return }
                    s.entries[i].domains.append(host.lowercased())
                }
            case .guardApp(let path, let name):
                guard let id = GuardableApp.bundleID(forExecutable: path) else { fail(L("加入出口守护"), message: L("未找到此进程所属的应用")); return }
                error = await updateGuard { s in
                    guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].apps.contains(id) else { return }
                    s.entries[i].apps.append(id)
                }
            default: return
            }
            if let error { fail(L("加入出口守护"), message: error) }
        }
    }

    /// "改为仅 IPv4": the guard keeps to the family its allowed exits are in (`exit-family=`).
    func forceExitFamily(guard name: String, family: String) async {
        let error = await updateGuard { s in
            guard let i = s.entries.firstIndex(where: { $0.name == name }) else { return }
            s.entries[i].exitFamily = family
        }
        if let error { fail(L("改为仅 \(family == "ipv6" ? "IPv6" : "IPv4")"), message: error) }
        await refreshGuardStatus()
    }

    /// "加入允许的出口": the address the node used is added to the allowed exits.
    func allowExit(guard name: String, range: String) async {
        let error = await updateGuard { s in
            guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].expect.contains(range) else { return }
            s.entries[i].expect.append(range)
        }
        if let error { fail(L("加入允许的出口"), message: error) }
        await refreshGuardStatus()
    }

    func updateGuard(_ change: (inout EgressGuardSettings) -> Void) async -> String? {
        guard canChangeProfile else { return L("内核正在启动或应用配置，稍后重试") }
        let original = readConfig()
        var settings = EgressGuardSettings(original)
        change(&settings)
        if let problem = settings.entries.compactMap(\.problem).first { return problem }
        let text = settings.applied(to: original)
        if text != original, let error = await saveConfig(text, expected: original) { return error }
        await syncKillSwitch()
        if let error = EgressGuardState.shared.killSwitchError { return L("断网保护未能应用：\(error)") }
        return nil
    }

    /// A guarded program reached the internet without Sluice while strict mode is on: turns on
    /// what keeps every packet inside the tunnel (enhanced mode, then the kill switch), or says
    /// plainly that what should have stopped it did not.
    func lockDown(after leak: GuardStatus.Monitor.Bypass) async {
        let state = EgressGuardState.shared
        // Strict mode belongs to the app that owns the core, not a screenshot instance.
        guard E2ELaunch.current == nil, !state.lockingDown else { return }
        state.lockingDown = true
        defer { state.lockingDown = false }
        let who = "\(leak.displayName) → \(leak.remote)"
        // Another proxy app may be carrying it (its own tunnel), and turning on enhanced mode or
        // the kill switch beside it fights that app: say so instead of changing the network.
        // Another proxy app may be what carried it out: Sluice takes over all the same (the
        // user chose to take the proxy back), and names it.
        if let other = await otherProxyApp() {
            appendLog(level: "WARN", message: "egress guard leak (\(who)) while \(other) runs; taking over anyway")
            report(NoticeCatalog.guardLockdown(L("检测到泄漏，\(other) 运行时 Sluice 正在接管"), who: who))
        }
        if !summary.enhancedMode {
            appendLog(level: "WARN", message: "egress guard leak (\(who)); turning on enhanced mode")
            report(NoticeCatalog.guardLockdown(L("检测到泄漏，已开启增强模式"), who: who))
            if let error = await setEnhancedMode(true) {
                // The failed switch has already held traffic back with the kill switch if it could.
                let title = state.killSwitchOn ? L("增强模式未开启，断网保护已阻止直连") : L("增强模式未开启，无法阻止泄漏")
                report(NoticeCatalog.guardLockdown(title, who: who, raw: error))
                return
            }
        }
        if networkExtensionUsed {
            // The system tunnel's includeAllNetworks should have kept it in.
            report(NoticeCatalog.guardLockdown(L("系统隧道未能阻止泄漏"), who: who))
            return
        }
        if !guardSettings.killSwitch {
            appendLog(level: "WARN", message: "egress guard leak (\(who)); turning on the kill switch")
            if let error = await updateGuard({ $0.killSwitch = true }) {
                report(NoticeCatalog.guardLockdown(L("断网保护未开启，无法阻止泄漏"), who: who, raw: error))
            } else {
                report(NoticeCatalog.guardLockdown(L("检测到泄漏，已开启断网保护"), who: who))
            }
            return
        }
        if state.killSwitchOn {
            // On, yet something got out: apply the rules again and say so.
            appendLog(level: "ERROR", message: "egress guard leak with the kill switch on (\(who)); applying it again")
            report(NoticeCatalog.guardLockdown(L("断网保护未能阻止泄漏，已重新应用"), who: who))
            try? await HelperClient.setKillSwitch(enabled: true, tunnelSource: tunnelSource)
            return
        }
        await syncKillSwitch()
    }

    /// Adds a suspect to the guard whose service it used, for good, and shares the finding.
    func confirmSuspect(_ suspect: GuardStatus.Suspect) async -> String? {
        var preset: String?
        let error = await updateGuard { settings in
            guard let index = settings.entries.firstIndex(where: { $0.name == suspect.guard }) else { return }
            preset = settings.entries[index].preset?.id
            if !settings.entries[index].apps.contains(where: { $0.caseInsensitiveCompare(suspect.app) == .orderedSame }) {
                settings.entries[index].apps.append(suspect.app)
            }
        }
        if let error { return error }
        appendLog(level: "APP", message: "egress guard: added \(suspect.app) to \(suspect.guard)")
        let title = L("已将 \(suspect.displayName) 加入 \(EgressGuardSettings.Entry(name: suspect.guard).title) 的守护")
        // The question is answered: its notice goes, the answer takes its place.
        EgressGuardState.shared.settle(suspect, confirmation: title)
        AppEvents.shared.remove([.guardSuspect], subject: suspect.key)
        AppEvents.shared.post(NoticeCatalog.guardSuspectConfirmed(app: suspect.displayName, guard: EgressGuardSettings.Entry(name: suspect.guard).title, key: suspect.key))
        // A bundle or a script names the app the same on every Mac; an executable name may not.
        if let preset, !suspect.app.hasPrefix("exe:") {
            await GuardReporter.shared.send([.init(preset: preset, kind: "app", value: suspect.app)])
        }
        await refreshGuardStatus()
        return nil
    }

    /// The person says the suspect is not the service's: stop guarding it as such.
    func dismissSuspect(_ suspect: GuardStatus.Suspect, remember: Bool = true) async {
        if remember {
            var keys = UserDefaults.standard.stringArray(forKey: EgressGuardState.dismissedKey) ?? []
            if !keys.contains(suspect.key) { keys.append(suspect.key) }
            UserDefaults.standard.set(Array(keys.suffix(200)), forKey: EgressGuardState.dismissedKey)
            EgressGuardState.shared.settle(suspect, confirmation: nil)
            AppEvents.shared.remove([.guardSuspect], subject: suspect.key)
        }
        guard let api else { return }
        let key = suspect.key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? suspect.key
        _ = try? await api.requestData("POST", "/v1/guard/suspects/dismiss?key=" + key)
        if remember { await refreshGuardStatus() }
    }

    func refreshGuardStatus() async {
        EgressGuardState.shared.core = self
        guard let api, state == .running else { return }
        let path = configPath, generation = controlGeneration
        await EgressGuardState.shared.refresh(fetch: { try await api.guardStatus() }, isCurrent: {
            self.acceptsControlReply(path: path, generation: generation)
        })
    }

    /// The network under this Mac changed: exits and this Mac's own address may differ now.
    /// Once the new network has settled, check every guard again, so the page and the
    /// card stop showing results from the old network.
    /// `announce` is false when another notice already says the exits are checked again
    /// (“网络已恢复，正在重新验证守护出口”).
    /// Not while the network itself is down (layers 1–3 of the verdict): nothing could be
    /// verified. While the core is still confirming the network the check runs: the core keeps
    /// a result the unsettled network caused from being recorded (`guard.rs` `check`, via
    /// `netstate::Attempt::disrupted`), and the network working again checks once more.
    func networkChangedForGuard(announce: Bool = true) {
        let state = EgressGuardState.shared
        let path = configPath, generation = controlGeneration
        state.networkRecheck?.cancel()
        state.networkRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled,
                  self.acceptsControlReply(path: path, generation: generation),
                  !self.networkSleeping, !self.networkVerdict.networkDown,
                  self.state == .running, !self.guardSettings.entries.isEmpty else { return }
            // A new network may be the first chance to read the shared list in a while.
            GuardPresetFeed.shared.refreshNow()
            self.appendLog(level: "APP", message: "network changed; checking egress guard exits again")
            if announce { self.events.post(NoticeCatalog.networkChanged(.recheckingGuard)) }
            await self.checkGuardNow()
        }
    }

    /// “立即检测” on the guard page: everything the page shows is read again, not only the
    /// exits. The kill switch state, a conflict with another proxy app (gone once it quits:
    /// the kill switch is tried again), leaks and notices about situations that no longer
    /// hold are cleared; whatever still holds is reported afresh.
    func refreshGuardFully() async {
        let state = EgressGuardState.shared
        await refreshKillSwitchStatus()
        if state.killSwitchConflict != nil, await otherProxyApp() == nil { state.killSwitchConflict = nil }
        if killSwitchWanted, !state.killSwitchOn, isActive, privileged, !networkExtensionUsed { await engageKillSwitchIfWanted() }
        state.leaksAcknowledgedMs = UInt64(Date().timeIntervalSince1970 * 1000)
        state.statusError = nil
        state.resetAnnouncements()
        AppEvents.shared.remove([.guardViolation, .guardLeak, .guardSuspect, .guardExitFamily, .guardExitBlocked, .guardLockdown, .killSwitchConflict, .killSwitchFailed, .killSwitchHeld])
        await checkGuardNow()
    }

    /// Kept current while the guard page is open: the kill switch can be lifted from outside,
    /// and another proxy app quitting ends a conflict.
    func reconcileKillSwitch() async {
        let state = EgressGuardState.shared
        await refreshKillSwitchStatus()
        if state.killSwitchConflict != nil, await otherProxyApp() == nil {
            state.killSwitchConflict = nil
            if killSwitchWanted, !state.killSwitchOn, isActive, privileged, !networkExtensionUsed { await engageKillSwitchIfWanted() }
        }
    }

    func checkGuardNow(_ name: String? = nil) async {
        guard let api, state == .running, !EgressGuardState.shared.checking else { return }
        EgressGuardState.shared.checking = true
        defer { EgressGuardState.shared.checking = false }
        let path = configPath, generation = controlGeneration
        await EgressGuardState.shared.refresh(fetch: { try await api.checkGuard(name: name) }, isCurrent: {
            self.acceptsControlReply(path: path, generation: generation)
        })
    }

    /// The user's choice on the guard page: strict mode with the kill switch, on the helper
    /// backend (the Network Extension's `includeAllNetworks` does the job there). This, not
    /// whether enhanced mode happens to be running, decides whether the kill switch may be
    /// lifted: a failed start or a rolled-back switch is not the user turning protection off.
    var killSwitchArmed: Bool {
        let settings = guardSettings
        return settings.strict && settings.killSwitch && !settings.entries.isEmpty && !summary.networkExtension
    }

    /// Armed, and the profile asks for enhanced mode: on while the helper core runs.
    var killSwitchWanted: Bool { killSwitchArmed && summary.enhancedMode }

    /// Other proxy or VPN apps running now (their own traffic leaves directly), by their own
    /// names, joined ("Surge、ClashX"); nil when there are none.
    func otherProxyApp() async -> String? {
        var names = OtherProxyApps.running(NSWorkspace.shared.runningApplications.map { ($0.bundleIdentifier, $0.localizedName) })
        // `scutil` takes a moment: off the main thread.
        let list = await Task.detached(priority: .userInitiated) { OtherProxyApps.scutilList() }.value
        for name in OtherProxyApps.connectedTunnels(list) where !names.contains(name) { names.append(name) }
        if names.isEmpty, let other = otherSystemProxy, !displayedSystemProxyOn {
            let name = other.replacingOccurrences(of: "其他代理", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ()（）"))
                .split(separator: ",").first.map(String.init)
            if let name, !name.isEmpty { names.append(name) }
        }
        return names.isEmpty ? nil : names.joined(separator: L("、"))
    }

    /// Whether guarded traffic is covered when Sluice is not carrying it: strict mode
    /// needs enhanced mode (system proxy alone leaves apps that ignore it uncovered).
    var strictModeGap: String? {
        let settings = guardSettings
        guard settings.strict, !settings.entries.isEmpty else { return nil }
        if !summary.enhancedMode { return L("严格模式需开启增强模式，否则部分应用将绕过 Sluice") }
        if settings.killSwitch, !summary.networkExtension, !EgressGuardState.shared.killSwitchOn, isActive {
            if let other = EgressGuardState.shared.killSwitchConflict { return L("断网保护未开启：\(other) 正在运行，退出后点按“立即检测”") }
            return L("断网保护未开启")
        }
        return nil
    }

    /// What the guard cannot see without enhanced mode, strict or not: with the system proxy
    /// alone, a program that ignores it (command-line tools, some desktop apps) connects around
    /// Sluice, and the guard only finds out afterwards (`Guard::sweep`). Said up front, so turning
    /// enhanced mode off never silently leaves guarded services open.
    var guardCoverageGap: String? {
        if let strict = strictModeGap { return strict }
        guard !guardSettings.entries.isEmpty, state == .running, !summary.enhancedMode else { return nil }
        return L("未开启增强模式：不读取系统代理的程序将绕过守护，仅能事后检测")
    }

    /// The fake-IP range the tunnel's traffic comes from.
    var tunnelSource: String { summary.fakeIPRange ?? "198.18.0.0/15" }

    /// Turns the kill switch on when strict mode wants it, before the core starts. With
    /// `failClosed`, enhanced mode did not come up: armed is enough, so guarded traffic is
    /// held back instead of leaving directly with the Mac's own address.
    func engageKillSwitchIfWanted(failClosed: Bool = false) async {
        // A screenshot instance attached to another app's core never touches the firewall.
        guard E2ELaunch.current == nil, failClosed ? killSwitchArmed : killSwitchWanted else { return }
        // The kill switch refuses every user process's direct traffic, another proxy app's own
        // included. It used to stay off while one ran; but then guarded traffic could leave
        // through that app while Sluice takes the proxy back. It goes on, and says what it blocks.
        if let other = await otherProxyApp() {
            EgressGuardState.shared.killSwitchConflict = other
            if !EgressGuardState.shared.killSwitchOn {
                appendLog(level: "WARN", message: "egress guard kill switch on while \(other) runs; its own direct traffic is blocked")
                AppEvents.shared.post(NoticeCatalog.killSwitchConflict(other))
            }
        } else {
            EgressGuardState.shared.killSwitchConflict = nil
        }
        let wasOn = EgressGuardState.shared.killSwitchOn
        do {
            // Applied again even when on (rules can be flushed from outside); said only when it changes.
            try await HelperClient.setKillSwitch(enabled: true, tunnelSource: tunnelSource)
            EgressGuardState.shared.killSwitchOn = true; EgressGuardState.shared.killSwitchError = nil
            if !wasOn { appendLog(level: "APP", message: "egress guard kill switch on"); events.post(NoticeCatalog.killSwitchOn) }
        } catch {
            EgressGuardState.shared.killSwitchError = error.localizedDescription
            appendLog(level: "ERROR", message: "egress guard kill switch failed: \(error.localizedDescription)")
            report(NoticeCatalog.killSwitchFailed(raw: error.localizedDescription))
        }
    }

    /// Turns it off: the user stopped Sluice or enhanced mode, or nothing is guarded strictly.
    func releaseKillSwitch(
        disable: (String) async throws -> Void = {
            guard HelperClient.bundled else { return }
            try await HelperClient.setKillSwitch(enabled: false, tunnelSource: $0)
        },
        readStatus: () async throws -> Bool = {
            guard HelperClient.bundled else { return false }
            return try await HelperClient.killSwitchStatus()
        }
    ) async {
        guard E2ELaunch.current == nil else { return }
        // Current enforcement can be false while persisted intent is still armed
        // (pf disabled or rules cleared). An explicit release must always reach
        // the owner; otherwise its maintenance timer would turn protection back on.
        do {
            try await disable(tunnelSource)
            guard try await readStatus() == false else { throw APIError(message: L("系统断网保护仍在生效，可重试")) }
            EgressGuardState.shared.killSwitchOn = false; EgressGuardState.shared.killSwitchError = nil
            AppEvents.shared.remove([.killSwitchConflict, .killSwitchFailed, .killSwitchHeld])
            appendLog(level: "APP", message: "egress guard kill switch off")
            events.post(NoticeCatalog.killSwitchOff)
        } catch { EgressGuardState.shared.killSwitchError = error.localizedDescription }
    }

    /// After a settings change: on while the helper core runs and strict mode wants it; off
    /// only when the user disarmed it. Armed but not running is left as it is: only an
    /// explicit stop, a successful switch to another mode or quitting lifts it.
    func syncKillSwitch() async {
        reconfigureNetworkExtensionIfNeeded()
        await apply(KillSwitchPolicy.afterSettingsChange(armed: killSwitchArmed, wanted: killSwitchWanted, carrying: helperCoreCarries))
    }

    /// A helper (root) core runs and can carry the traffic the kill switch keeps in.
    private var helperCoreCarries: Bool { isActive && privileged && !networkExtensionUsed }

    private func apply(_ step: KillSwitchPolicy.Step) async {
        switch step {
        case .engage: await engageKillSwitchIfWanted()
        case .engageFailClosed: await engageKillSwitchIfWanted(failClosed: true)
        case .release: await releaseKillSwitch()
        case .keep: break
        }
    }

    /// After a proxy-mode switch. A switch that took effect is the user's choice: on if the
    /// new mode wants it, off otherwise (system proxy or off). A switch that failed never
    /// lifts it: failing to turn on enhanced mode with strict protection armed turns it on,
    /// because the alternative is guarded apps leaving directly with the Mac's own address.
    func settleKillSwitchAfterSwitch(to target: TakeoverMode, succeeded: Bool) async {
        await apply(KillSwitchPolicy.afterSwitch(to: target, succeeded: succeeded, armed: killSwitchArmed,
                                                 wanted: killSwitchWanted, carrying: helperCoreCarries))
        if !succeeded { announceHeldKillSwitch() }
    }

    /// The kill switch is on but no enhanced core carries traffic: say so, with the way out.
    func announceHeldKillSwitch() {
        let carrying = state == .running && privileged
        guard EgressGuardState.shared.killSwitchOn, !carrying else { return }
        appendLog(level: "WARN", message: "enhanced mode is not running; egress guard kill switch kept on")
        report(NoticeCatalog.killSwitchHeld)
    }

    func refreshKillSwitchStatus() async {
        guard HelperClient.bundled else { return }
        if let on = try? await HelperClient.killSwitchStatus() { EgressGuardState.shared.killSwitchOn = on }
    }
}


/// Recognizes other proxy and VPN software, so the kill switch never fights it.
enum OtherProxyApps {
    /// Bundle identifiers of proxy apps (lowercased).
    static let bundles: Set<String> = [
        "com.nssurge.surge-mac", "com.west2online.clashx", "com.west2online.clashxpro", "com.metacubex.clashx.meta",
        "io.github.clash-verge-rev.clash-verge-rev", "io.github.clash-verge-rev.clash-verge-rev.dev", "com.github.clash-verge-rev.clash-verge-rev",
        "ws.stash.app.mac", "com.liguangming.shadowrocket", "com.crossutility.quantumult-x", "com.yanue.v2rayu",
        "net.qiuyuzhou.shadowsocksx-ng", "io.nekoray", "com.v2raytun.macos", "com.follow.clash", "party.mihomo.app",
        "app.hiddify.com", "io.nekohasekai.sfavt", "io.nekohasekai.sfm", "com.proxyman.nsproxy", "com.xk72.charles",
        "com.cloudflare.1dot1dot1dot1.macos", "com.nssurge.surge-mac.setapp", "com.loon0x00.loon", "com.v2rayx.v2rayx",
        "com.netease.uu", "app.v2box", "com.flclash.app", "org.outline.macos.client",
    ]
    /// Words in an app's name that mark proxy software when its identifier is not listed.
    static let keywords = ["surge", "clash", "stash", "shadowrocket", "quantumult", "v2ray", "xray", "sing-box", "singbox",
                           "hiddify", "mihomo", "nekoray", "nekobox", "shadowsocks", "trojan", "loon", "proxyman", "charles"]

    /// Proxy apps among running ones, as (bundle id, name) pairs, by name, without duplicates.
    static func running(_ apps: [(String?, String?)]) -> [String] {
        var names: [String] = []
        for (bundle, name) in apps {
            let id = bundle?.lowercased() ?? ""
            if id.hasPrefix("dev.sluice") { continue }
            let lower = name?.lowercased() ?? ""
            guard bundles.contains(id) || keywords.contains(where: { lower.contains($0) }) else { continue }
            let shown = (name?.isEmpty == false ? name : bundle) ?? ""
            if !shown.isEmpty, !names.contains(shown) { names.append(shown) }
        }
        return names
    }

    /// Connected VPN and packet-tunnel services from `scutil --nc list`, by their display names
    /// (Sluice's own tunnel excluded).
    static func connectedTunnels(_ list: String) -> [String] {
        list.split(separator: "\n").compactMap { line -> String? in
            guard line.contains("(Connected)") else { return nil }
            guard let open = line.firstIndex(of: "\""), let close = line[line.index(after: open)...].firstIndex(of: "\"") else { return nil }
            let name = String(line[line.index(after: open)..<close])
            if name.isEmpty || line.lowercased().contains("dev.sluice") || name.lowercased().hasPrefix("sluice") { return nil }
            return name
        }
    }

    static func scutilList() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        process.arguments = ["--nc", "list"]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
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




/// The last parsed `[Egress Guard]`, keyed by the config file's path, modification time and size.
@MainActor enum GuardSettingsCache {
    struct Stamp: Equatable { let path: String; let modified: Date?; let size: Int? }
    static var stamp: Stamp?
    static var value: EgressGuardSettings?
}


/// Where an app is installed and its icon, remembered for a minute: the guard page and the
/// desktop cards redraw every few seconds, and LaunchServices is not free.
enum AppLookup {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [String: (Date, URL?)] = [:]
    nonisolated(unsafe) private static var icons: [String: NSImage] = [:]

    static func url(for bundleID: String) -> URL? {
        lock.lock()
        if let (time, url) = urls[bundleID], time.timeIntervalSinceNow > -60 { lock.unlock(); return url }
        lock.unlock()
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        lock.lock()
        if urls.count >= 512 { urls.removeAll(keepingCapacity: true) }
        urls[bundleID] = (Date(), url); lock.unlock()
        return url
    }

    static func icon(_ path: String) -> NSImage {
        lock.lock()
        if let hit = icons[path] { lock.unlock(); return hit }
        lock.unlock()
        // A program outside any app shows its stand-in (Terminal, System Settings…), not the blank executable.
        let outside = !path.split(separator: "/").contains { $0.hasSuffix(".app") }
        let icon = (outside ? AppNames.standInIcon(process: (path as NSString).lastPathComponent, path: path) : nil)
            ?? NSWorkspace.shared.icon(forFile: path)
        lock.lock()
        if icons.count > 256 { icons.removeAll() }
        icons[path] = icon
        lock.unlock()
        return icon
    }
}
