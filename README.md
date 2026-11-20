# Sluice

Rule-based network proxy (command-line core and macOS TUN mode).

The current stable release is 1.0.10. Installers are available from [the official download page](https://sluice.top/download.html). The macOS app uses ad-hoc signing and has not yet been notarized by Apple.

Server deployments start with a disk-space check and cleanup of obsolete build outputs and transfer files, while preserving releases, downloads and backups; see [deployment cleanup](deploy/README.md#pre-deployment-cleanup).

## Usage

```bash
cargo build --release
./target/release/sluice check examples/sluice.conf
./target/release/sluice route examples/sluice.conf www.google.com
./target/release/sluice run examples/sluice.conf
```

CLI commands exit quietly when their output pipe closes, without generating a crash report.

Then point the system or app proxy at `127.0.0.1:6252` (HTTP) or `127.0.0.1:6253` (SOCKS5).

## Current features

- Inbound: HTTP proxy (CONNECT and plain HTTP), SOCKS5 (CONNECT and UDP ASSOCIATE, no auth)
- Outbound: DIRECT, REJECT, SOCKS5/SOCKS5-TLS, HTTP/HTTPS/HTTP2 CONNECT, SSH, TUIC v5, WireGuard, Snell (including v5 QUIC and reusable TCP), TrustTunnel (HTTP/2 or HTTP/3), MASQUE (HTTP/2 or HTTP/3 CONNECT-IP, dynamic addresses and mTLS), Shadowsocks, Trojan, AnyTLS, VLESS (including REALITY and Vision), VMess (AEAD and legacy, including none/zero body modes), Hysteria2 (including Salamander and port hopping through UDP-capable relay prefixes), and Hysteria v1 (protocol 3: auth, xplus obfuscation, port hopping; `protocol: udp` only). Exact parameters and supported combinations are defined in `src/config.rs`.
- Transports for VMess / VLESS / Trojan: TCP, TLS, WebSocket, HTTP Upgrade, gRPC, and XHTTP. Shadowsocks supports AEAD, Shadowsocks 2022 (including multi-user identity headers) and the legacy stream ciphers, with built-in obfuscation, selected SIP003 plugins and ShadowTLS v3. ShadowsocksR (TCP and UDP; origin, auth_aes128_md5/sha1 and auth_chain_a/b with plain, http_simple, http_post or tls1.2_ticket_auth obfs) is supported for older subscriptions.
- UDP over supported outbounds:
  - DIRECT and SOCKS5 UDP ASSOCIATE
  - TUIC v5 (QUIC datagrams or streams), WireGuard, Snell v3/v4, TrustTunnel, MASQUE
  - Shadowsocks (per-packet AEAD)
  - VMess and VLESS (XUDP over Mux, preserving datagram boundaries)
  - Trojan (UDP ASSOCIATE framing)
  - AnyTLS (UoT v2)
  - Hysteria2 (QUIC datagrams, with fragmentation)
  - Hysteria v1 (QUIC datagrams, with fragmentation; one held stream per UDP session)
- WireGuard/MASQUE handle large IPv4 and IPv6 UDP datagrams with MTU-aware fragmentation/reassembly. Reusable tunnel sessions are scoped to resolved relay prefixes; switching a WireGuard path closes the previous tunnel to avoid endpoint roaming.
- Profiles also support `load-balance` with `persistent=true`, `[Map Local]`, DNS `always-real-ip` glob exceptions, and `[Network DNS]` (upstream DNS chosen by SSID, router, interface type or local subnet).
- Rules: DOMAIN, DOMAIN-SUFFIX, DOMAIN-KEYWORD, GEOSITE (e.g. `GEOSITE,category-ads-all,REJECT`, native geosite.dat with attributes and negation; downloads/caches the MetaCubeX database by default, or set `geosite-db` to a local file/URL), IP-CIDR / IP-CIDR6 (`no-resolve`), GEOIP (needs `geoip-db`), FINAL
- More rules: PROCESS-NAME (owning process of the client socket, via libproc; in TUN mode other users' processes need root), DST-PORT (`443`, `8000-9000`, `>1024`), IN-PORT, SRC-IP, PROTOCOL (TCP/UDP/HTTP/HTTPS/QUIC), URL-REGEX (full URL for plain HTTP through the HTTP inbound, `https://host/` for CONNECT), IP-ASN (needs `asn-db`, e.g. GeoLite2-ASN.mmdb), and logical `AND,((DOMAIN,a.com),(DST-PORT,443)),Proxy` / `OR` / `NOT`. All of these also work inside RULE-SET files
- `GET /v1/connections` lists recent routing decisions (with `process` when a PROCESS-NAME rule looked it up); `/v1/route` accepts `process=`, `src=` and `proto=`
- `GET /v1/connections/active` lists live TCP connections and routed UDP/QUIC flows, including per-flow bytes and rates; closing a flow through the API ends it.
- Rule sets: `RULE-SET,<url|file>,Policy` (text rule lists) and `DOMAIN-SET,<url|file>,Policy` (domain lists, `.example.com` = with subdomains; YAML `payload:` lists also accepted). Remote lists are cached in the profile owner's `~/Library/Caches/Sluice` and refreshed every `rule-set-update-interval` seconds (default 86400).
- Ordinary cores, helper cores and Packet Tunnel builds use the same cache selected by profile ownership, independent of process HOME or root identity. Cache writes use private, owner-readable files and publish only after the complete resource/configuration build succeeds; failure, cancellation and superseded refreshes retain the previous bytes. Blank or notice-only remote subscription responses cannot replace old nodes. Startup uses valid cached remote resources immediately. Subscription download failures include a redacted cause in logs, even before the API is ready. Cold downloads share a 15-second budget; unfinished resources refresh after API readiness through the active route. Until loaded, missing rules are inactive and empty proxy groups reject traffic.
- Subscriptions: `Group = select, policy-path=<url|file>, policy-regex-filter=<regex>, update-interval=86400` imports supported share links (`ss://`, `ssr://`, `vmess://`, `vless://`, `trojan://`, `anytls://`, `hysteria2://`/`hy2://`, `hysteria://`, `tuic://`, `wireguard://`/`wg://`, `snell://`, `ssh://`, and `socks5://`/`http(s)://` proxies), INI proxy lines, YAML (`proxies:`), or sing-box JSON (`outbounds`). Unsupported entries are skipped and reported; Vision and Hysteria2 port hopping are supported when their parameters are valid. Groups sharing a URL share its nodes.
- The sidebar opens on the current profile and its kind; it switches, creates and imports profiles. **New profile** makes a **smart profile** (recommended): nodes from one or more subscriptions, groups and rules from a built-in Sluice template (`sluice:template/smart-cn` or `smart-global`, a `[Subscription]` with `template=true`) regenerated on every load — regions from node names (only regions with nodes are shown, high-rate nodes stay out of automatic selection), service groups for AI (never Hong Kong by default), Telegram, streaming, Google, Apple and Microsoft, and mainland China direct rules in `smart-cn`. Templates update from `https://sluice.top/downloads/templates/` only when signed with the release key, unchanged, compatible and limited to groups and rules (`scripts/publish-templates.sh`, run by `site-release.sh`); otherwise the built-in copy is used. `sluice smart-profile <base.conf> <smart-cn|smart-global> <name=url>...` prints one. Subscriptions accept `policy-regex-exclude`. **Confirm exit regions** on the nodes page looks up each node's exit through it (on request only) and stores the region by server in `<profile>.conf.node-regions.json`; template region groups (`sluice-region`, native `node-region=`) place confirmed nodes by their actual exit instead of their names. A **custom profile** is blank, optionally with one subscription's nodes. The rules page lists a followed profile's loaded rules, disables source rules from their context menu and edits local rules in a sheet; subscriptions are a view of the nodes page; the profile file page edits the text.
- Independent profile import uses the same node decoder in both modes. **Nodes only** keeps local network and DNS settings and creates a selectable default egress. **Complete configuration** converts supported INI, Clash YAML, and sing-box JSON groups, ordered routing and DNS settings, including destination domain and IP rules from sing-box `.srs` sets and Clash GeoSite/GeoIP data. By default it creates a **managed profile**: the source becomes a `[Subscription]` with `import-groups=true, import-rules=true`, and its rules load at a `SUBSCRIPTION-RULES,<name>` line on every update, so groups and rules follow the source (Surge `#!MANAGED-CONFIG interval=` sets the update interval). Without it, groups and rules are copied once as editable local entries. A managed profile can override an upstream group by defining one under its reference (`@Source/group/Name = …`) and skip upstream rules by stable ID (`SUBSCRIPTION-RULES,<name>,skip=<id>|<id>`; IDs are listed by `sluice catalog`). **Stop following source** in the profile list (`sluice detach-profile`) turns its groups and rules into local entries in place, keeping overrides, skips and node choices. Node choices are also remembered by server, so a node the provider renames stays chosen. Clash `<<:` merge keys, `proxy-providers` (as subscriptions), `use`/`include-all*`/`filter`/`exclude-filter`/`exclude-type`, `DOMAIN-WILDCARD`, `SRC-PORT`, `SRC-IP-CIDR`, `PROCESS-PATH(-REGEX)`, `PROCESS-NAME-REGEX` and `SUB-RULE` rules, inline rule providers, mihomo `.mrs` rule sets (read natively as `MRS-SET`), rule sets inside logical rules, look-around group filters, `empty-fallback`, provider-only profiles, `type: direct` nodes and `dialer-proxy` (as a relay chain) are converted; a subscription node that cannot be built is skipped instead of failing the profile; performance-only node and group options are left out without dropping the node or group. Clash YAML and Surge INI imports skip unsupported individual nodes, groups, rules and settings where safe, and refuse an import whose default route would reach no node. Remote `[MITM]` sections are not imported. The preview shows lost nodes, group members, groups, subscriptions or rules and the number of unused performance options; the source format, item counts and compatibility keys are uploaded without a visible notice and contain no source text, URL, node, domain or credential. Use `sluice import-profile <source> <base.conf> <name> [--nodes-only | --managed]`. AnyTLS custom padding, each node's UDP policy, WebSocket authentication headers, and quoted credentials are preserved. Imported proxy bootstrap DNS can fall back to the system resolver for proxy endpoints when the configured servers time out. Request DNS continues to use the configured policies.
- Clash Shadowsocks nodes can include `client-fingerprint` when their transport does not use it, including plain Shadowsocks, simple-obfs and v2ray-plugin. WebSocket nodes accept legacy `ws-path`/`ws-headers` alongside `ws-opts` when their values agree. Full Clash imports report node and group compatibility issues together and remove unavailable members without discarding the entire group. Clash load balancing retains `consistent-hashing`, `round-robin` and `sticky-sessions`; `default-selected` becomes a manual group's initial choice. TLS ALPN options and UDP disabling survive import and native export. Clash DNS fallback filters retain their response-selection behavior.
- Independent subscription sources: `[Subscription]` entries such as `Airport = policy-path="https://example.com/sub"`. Groups can flatten multiple sources with `use=Airport-A|Airport-B`, optionally filter dynamic nodes with `node-filter="HK|JP"`, `node-exclude-filter` and `node-exclude-type`, or pin individual nodes by source-scoped references such as `@Airport-A/HK`. `sluice nodes <config>` lists references without credentials. Existing `policy-path` groups remain supported and can also be used as sources. Removed pinned nodes are skipped; empty groups reject traffic.
- Subscription library: `subscriptions.library` next to the profiles holds `[Subscription]` sources (address, User-Agent, update interval) once; a profile refers to one as `Name = library[, policy-regex-filter=…, policy-regex-exclude=…]`, resolved when the profile loads. Smart profiles, imports and the app's “Add subscription” store sources there by default; a profile's own subscriptions can be moved in one by one or merged for every profile at once (same address and User-Agent → one entry). The library window renames an entry across every profile that uses it (references and saved choices follow), edits it, and deletes unused entries. A name the library lacks fails that source only. Downloads are cached by address and User-Agent per user, so profiles sharing a source share its download.
- Subscriptions import nodes plus usage and expiry (`subscription-userinfo`) only. Groups are written by the user and may mix nodes from any source. `import-groups=true` on a source still imports its INI `[Proxy Group]` / YAML `proxy-groups` under source-scoped names, for older profiles. Each update records added and removed nodes (`change` in `GET /v1/subscriptions`) and the entries it could not use (`skipped`: name, reason and a report key such as `node-type:hysteria`; the subscription card lists them, and only the keys and counts are uploaded); `POST /v1/subscriptions/update` downloads every source now, and the app notifies on changes. Adding a node source leaves the profile's rules, listeners and DNS intact. `sluice catalog <config>` inspects nodes/groups with no listeners, and `sluice probe <config> <node> [url]` measures one outbound without starting proxy/TUN services. Profile switches restore the target profile's own saved choices rather than carrying choices between identically named groups.
- The policy page folds groups by profile and subscription source, with read-only previews for inactive profiles, default egress chains and rule/group references. Create a group using multiple sources, copy an imported group into an owned group, set a default or attach a domain/process rule. Independent profile import copies supported upstream rules as an editable snapshot and keeps device settings for converted INI/YAML input; native Sluice profiles retain their own settings. Importing does not activate the profile.

- Policy groups (nestable):
  - `select`: switchable at runtime
  - `url-test`: lowest latency, with `tolerance` to avoid flapping
  - `fallback`: first healthy option in order
  - `load-balance`: random among healthy options per connection
  - Referenced automatic groups probe `url` (default `https://www.gstatic.com/generate_204`) every `interval` seconds through each option; background checks follow routing mode and selected manual branches. Manual testing remains available for all groups.
- Control API (`api-listen`):
  - Listens only on loopback. `POST`, `PUT`, and `DELETE` require `Authorization: Bearer <token>`.
    The core rotates the 0600 token at each start in `~/Library/Application Support/Sluice/api-token-<port>`;
    the macOS app reads it automatically. For a command line request, use
    `curl -H "Authorization: Bearer $(cat "$HOME/Library/Application Support/Sluice/api-token-6170")" -X POST http://127.0.0.1:6170/v1/reload`.
  - `GET /v1/policies`
  - `POST /v1/policies/<group>?select=<option>`
  - `POST /v1/policies/<group>/test` (run a health check now)
  - `GET /v1/route?target=host:port`
  - `POST /v1/reload`
  - `GET /v1/ip-info?policy=<node-or-group>` (public IP, country/region/city and ISP, queried through that outbound)
  - `GET /v1/traffic` (bytes up and down, open connections)
  - `GET /v1/guard`, `POST /v1/guard/check` (egress guard state and an immediate exit check)

## HTTPS decryption and rewriting

`sluice mitm gen-ca` creates a CA in `~/Library/Application Support/Sluice` (`ca.crt`,
`ca.key`). Sluice never installs it; trust it yourself with the
`sudo security add-trusted-cert ...` command it prints. Then:

```ini
[MITM]
hostname = *.example.com, example.com, -skip.example.com   # host[:port], default port 443
# ca-p12 = <base64 or path>   ca-passphrase = ...   (or ca-cert / ca-key PEM paths)
skip-server-cert-verify = false
h2 = true

[URL Rewrite]
^https?://example\.com/old https://example.com/new 302      # 302 | 307 | reject | header

[Header Rewrite]
http-request ^https://example\.com/ header-add X-Foo bar      # header-add | header-del | header-replace
http-response ^https://example\.com/ header-del Server

[Body Rewrite]
http-response ^https://example\.com/ "Example Domain" "Sluice Domain"
```

Decryption covers the HTTP and SOCKS5 inbounds and enhanced mode. Rewrites also apply to
plain HTTP. Each decrypted request is routed separately, so URL-REGEX rules see the full
`https://` URL. In `/v1/connections` these requests show up with `url` and `"mitm": true`.
Enhanced mode also decrypts HTTP/3 over QUIC v1 for matched hosts, sharing the same CA,
rewrites and per-request routing. Bounded ClientHello/Initial inspection supports SNI
matching for real-IP destinations; unmatched flows retain their original bytes.
ECH-hidden SNI and native QUIC v2 termination remain outside this support.

## macOS app

Dialog text fields, multiline inputs and selectors share a quiet cool-grey surface in light
and dark mode. Hover strengthens the edge, keyboard focus uses a sapphire outline, and
disabled controls dim consistently. Field-specific validation keeps its explanation and
marks the affected input.

Toolbar actions show icons and titles when the row has room and collapse to icons in narrow windows. All app-provided hover help, including informational labels and native log cells, shows its complete text after 1.5 seconds of continuous hover on the shared floating surface. Help follows the app’s light and dark palette, keeps short text on one line, wraps longer text within 380 pt, and stays on screen. Leaving, clicking, scrolling, switching windows or removing the control cancels both pending and visible help. The panel draws text at an explicit size without hosting-controller constraint feedback. It does not shift adjacent controls or intercept clicks.

The license sync action shows progress in its icon area while keeping its title upright
and its layout stable, including when the settings page opens during background synchronization.

Crash scanning ignores legacy core panic files that record only a closed stdout/stderr pipe. Panic uploads preserve the core version recorded in the file and summarize the actual panic reason.

The macOS app collects routine status, warnings, errors, helper/authorization prompts and background update notices in the toolbar's Events popover. It shows severity, timestamps, expandable details, recovery actions and an unread count; up to 100 events are kept for the current run, with recent duplicates merged and a clear-all action. Only urgent network rollback or shutdown failures retain an automatic error sheet. User-requested confirmations, sign-in, update flows and macOS permission prompts remain interactive. Crash-report consent is requested through an event; nothing is uploaded until the user selects Send or has previously enabled automatic reports.

Before enabling enhanced mode, the app checks the configured fake-IP TUN address against existing interfaces. A collision preserves the working core, configuration and network settings and offers Use System Proxy in Events. Release the other proxy's TUN before retrying enhanced mode; changing the subnet alone does not coordinate competing default routes.

The macOS diagnostics export shows the saved file with a Finder shortcut and a dismiss button; dismissing the notice keeps the ZIP file.

Automatic startup shares the manual takeover queue, so a later click replaces the pending mode. Control API requests retry once after a 401 only when the local credential has rotated; missing or rejected credentials show a recovery hint.

When macOS is updating network preferences, the helper retries the system proxy lock for up to 2.5 seconds of backoff. If the lock stays busy, the app reports that macOS is still updating its settings and rolls back any earlier steps in the switch.

Only the application's root state instance enables startup process reconciliation and owns the license-expiry callback. State models created by tests or previews do not discover or stop an existing core, even when their profile uses the same control API port as the running app.

Profile switches use existing caches immediately and refresh expired resources in the background; restart validation uses `check --cached`. Probe failures remain in logs and per-node results without a modal popup, and profile switching invalidates obsolete group tests. Helper installation prompts stay deduplicated until installation and readiness checks finish. Profile switches and manual reloads allow up to 120 seconds for subscriptions and rule sets to load. Reloads and background refreshes retain the live configuration when a subscription fails without a usable cache; an explicitly empty subscription can still remove nodes. Feedback summaries and descriptions redact links and credentials before upload. Diagnostic bundles include the current and previous redacted Helper core logs. A Helper request timeout ends only that request and retains the connection that owns the core; unknown root-core exit codes are reported as unknown.

Sleep and wake recovery stays quiet until the proxy recovers, including slow Wi-Fi/DHCP recovery and retry backoff. Background recovery failures and ordinary action errors stay in the Events popover, without opening the main window.

The app waits for the control API to confirm startup before enabling the system proxy. After wake, it gives the network time to settle and retries silently if Enhanced Mode still has no default route.

Diagnostic feedback accepts up to five optional images or files. User-selected files are sent as provided alongside the redacted diagnostics. The original attachments and the final ZIP each have an 8 MB limit.

Official updates select an Apple Silicon or Intel package for the Mac's hardware, including Intel builds running under Rosetta. The universal update feed remains available for older clients; they gain smaller downloads after upgrading to a version with architecture selection. Custom feeds are preserved. See [release instructions](docs/release.md) for publishing all three signed feeds.

`scripts/build-app.sh` builds `dist/Sluice.app`, a SwiftUI app with the core embedded. Normal mode
runs the core as a child process; enhanced mode uses a privileged helper. The app controls both
through the loopback control API, so the config needs `api-listen`.

- **Activity**: running state, live traffic, start/stop, and listen addresses. Subscription traffic shows only the active profile's subscriptions; switching profiles keeps recorded history for switching back.
- **Settings**: system proxy and enhanced-mode takeover, helper status, launch at login,
  app visibility and appearance. The switches use the same installed helper and remain
  clickable while a previous switch is completing. First helper installation or approval
  requires a one-time macOS authorization.
  Toolbar mode switches and desktop-card toggles share the standard secondary glass button style used by Save current account and Refresh status, without an additional shared background; their on state changes the label, icon and dot only.
- **Requests**: recent routing decisions and live connections, with filtering. Recent requests retain stable IDs and ordering across partial or delayed refreshes; up to 2000 records remain available across core restarts.
- **Policy**: routing mode, `select` groups, latency and health checks.
- **Subscriptions** and **Nodes**: add sources, share links or proxy lines; see usage and
  expiry.
- **Rules**: the ordered rule list, top to bottom, first match wins.
- **Logs** and **DNS Cache**: core output and cached resolutions. Long log messages scroll horizontally, retaining the horizontal position while following new lines.
- **Profile**: edit the file. Changes are validated with `sluice check` before saving, then
  applied by hot reload.
- **Extensions › ChatGPT Accounts**: install, disable, update or remove the separate ChatGPT desktop account extension.
  Adding an account saves the current login, normally quits and reopens the desktop on its official sign-in screen, then automatically captures the completed ChatGPT or API key login.
  It saves account credentials in a dedicated Keychain service, reads subscription quota windows,
  and switches the existing desktop app's file-based login. After confirmation, Sluice
  requests a normal ChatGPT exit, waits, activates the account, and reopens the desktop.
  If the account switches and the desktop fails to reopen, Sluice prompts you to open ChatGPT manually.
  Independent CLI sessions must finish before adding or switching accounts. API key cards show usage-based billing instead of subscription quotas.
  Choose an installation folder or migrate the installed executable; account storage stays in place.
  Quotas use readable periods such as five hours and one week, based on the service response.
  Two account cards share each row, with quota windows stacked inside each card.
  Both tools show banked reset-card types, quantities and expiry times in a collapsed disclosure.
  Refresh Status checks the local ChatGPT login and updates the five-hour quota, weekly quota, and reset cards for all saved subscription accounts.
  Manual refresh shows progress and the result in the same button. Background refresh keeps the account layout in place.
  Enabled extensions refresh subscription usage every three minutes while Sluice runs, including outside the Extensions page.
  A highlighted plan badge appears beside the account name, and the desktop action is labeled Open ChatGPT.
  Both account pages share typography, spacing, and quota tracks. Remaining quota below 40% is red and 40% or more uses the app's standard blue; subscription traffic follows the same line (red once more than 60% is used). Red darkens slightly as quota decreases.
  Five-hour quotas show “X 小时 X 分钟后重置”; weekly quotas show “X 天 X 小时 X 分钟后重置” (localized in English as “Resets in …”).
  Countdowns update every minute; hovering shows the exact reset date. Past reset times show a waiting status until refreshed.
  Actions use visible text labels. The More menu holds rename and remove actions.
  Installed-extension settings are collapsed by default.
  It leaves conversations, databases and configuration untouched; cross-account continuation
  and cloud history availability still depend on the desktop app. Quota checks never rotate tokens;
  expired authorizations require another official login. The download feed must be published
  separately; developers can install the signed extension executable from a file. See the
  [user guide](docs/user-guide.md#chatgpt账号管理) and [extension release steps](docs/release.md#codex-账号扩展的独立发布).
- **Extensions › Claude Accounts**: download and install the separate Claude account extension, then add account cards and sign in through the existing Claude desktop app.
  Adding an account opens Claude's official sign-in without requiring a remark, then automatically reads the email, plan and quota.
  Claude API Key and Console sign-ins are detected from that desktop profile's API configuration and shown as API usage-based billing, without subscription quota tracks or a Claude Code linking step. API keys remain in Claude's storage; only non-secret metadata reaches Sluice.
  Sluice requests a normal quit and reopens Claude with the selected card's separate data folder.
  Both extensions share online downloads, file installation, custom install folders, migration, disabling and uninstalling.
  Updating Sluice does not replace separately installed extensions. Claude workers advertise supported capabilities; an older worker is explicitly rejected even when its displayed version matches the app.
  The default card opens Claude's standard data folder. Both account tools share the same two-column layout.
  Quota refresh uses the matching desktop profile's existing sign-in and selected organization to fetch five-hour and weekly limits.
  Refresh Status checks Claude locally when the desktop is closed or signed out. While it is open and signed in, it also refreshes saved profiles with valid desktop logins. Automatic quota refresh applies to the active, signed-in profile. Closing Claude stops network requests, and background checks do not open Keychain prompts.
  Claude account cards show the signed-in email and official plan instead of a default-profile or organization title.
  macOS may ask for Keychain access on the first refresh. No separate Claude Code login or linking step is required.
  See the [user guide](docs/user-guide.md#claude账号管理).
- **Extensions › Egress Guard**: name the exit IPs a service such as ChatGPT or Claude must use. By default the guard only watches: traffic keeps the path your rules and outbound mode give it, and is let through only when the chosen node's measured exit is in range (`mode=route` instead sends it through a group of your choice). Its apps and domains then only go through nodes whose measured exit is in range (checked three times through each node against the service's own edge, and never this Mac's own address); everything else is rejected, whatever the rules or outbound mode say. Strict mode (the default) adds a kill switch so guarded traffic cannot leave while Sluice is stopped or crashed: a pf anchor on the helper backend, `includeAllNetworks` on the Network Extension. Any app can be guarded in one click from the running apps; a "Mail and Safari web content" guard covers tracking pixels and links in mail (WebKit's network process, ports 80/443 only). Guarded names are answered by the fake-IP DNS for every record type and never sent upstream, apps' own DNS-over-HTTPS/TLS is refused in strict mode, and WireGuard/MASQUE nodes resolve guarded names through the node. Configured in `[Egress Guard]`; see the [user guide](docs/user-guide.md#出口守护).
  The guard page shows service exits before protection options. Checks expose progress and status-read failures, and manual watch-mode checks follow the current rule-selected nodes. Turning the kill switch off also removes its system rules and confirms they are gone. Exit selection counts distinct addresses when nodes share an exit, and the result popover sizes to its content. Rule-selected node notices wrap the full name and clear when the checklist changes; late lookups cannot overwrite a newer selection.
- **Menu bar**: status, start and stop, group selection, and the system proxy toggle.
  A small helper, SluiceMenuBar inside Sluice.app, shows the icon so its menu opens over full-screen apps, and quits with Sluice. The app removes its own status item while the helper is connected, creating a fallback only when the helper is unavailable; reconnect checks recover even if the initial handshake was missed and resend the current label. Appearance notifications retain the image cache, so assigning a status image cannot start a redraw loop.
- **Enhanced mode**: the app runs the core as root through the approved helper and follows its
  log in `~/Library/Logs/Sluice`. The optional Network Extension build embeds the Rust core
  in a packet tunnel provider. See [Network Extension usage](docs/user-guide.md#network-extension-与-icmp) and [helper setup](docs/helper.md).

The default config lives in `~/Library/Application Support/Sluice/sluice.conf`, and is created on
first launch.

`sluice convert <share-link>` prints a share link as a `[Proxy]` line.

## Hot reload

Sluice reloads the config, without dropping connections, in these cases:
- the config file changes (checked every 2 s)
- `POST /v1/reload` is called
- a subscription's `update-interval` elapses

New connections use the new config, and existing ones finish on the old one. A config with
errors is rejected and the running one is kept. Manual choices in groups, and health-check
results, carry over wherever the group and option still exist. Listen addresses and
enhanced-mode settings only apply after a restart.
Startup uses existing remote-resource caches immediately, including expired ones, then
refreshes them after readiness using the active route. Downloads do not block control
operations; an obsolete refresh cannot overwrite a newly selected profile. Missing caches
still require an initial download, and manual updates retain their normal fetch behavior.
Enhanced mode changes made in the app restart the core through the helper, waiting for
network cleanup before starting in the new mode. Manual select-group choices are saved
in `<config>.selections.json` and shared by user/root cores. Listen/TUN changes are
rejected by hot reload and require a restart. `SIGINT`, `SIGTERM`, and `SIGHUP` shut down
the core and restore routes/DNS; shutdown is bounded to eight seconds.

## Enhanced mode (macOS)

Set `enhanced-mode = true` and run with `sudo`. Sluice creates a utun device and routes
`0.0.0.0/1` and `128.0.0.0/1` into it. It also points every network service's DNS at a fake-IP
server (`198.18.0.2`), so domain rules still work for apps that ignore proxy settings.

Sluice's own connections are bound to the physical interface (`IP_BOUND_IF`) and use the
real upstream DNS, so they never loop back into the TUN. When another VPN holds the default
route, they still use the first physical service (its gateway and DNS) rather than that VPN's
tunnel, whichever started first; `tun-excluded-routes` hands networks back to the system, and
`Corp = direct, interface=utun4, dns-follow-interface=true` sends rule-matched traffic (and its
DNS) through a chosen interface such as a corporate VPN. Routes and DNS are restored on exit.
After a crash, the next start restores DNS from `/var/tmp/sluice-dns-backup`.

If the physical interface is the primary one, Sluice adds a default route scoped to it while
running, because macOS keeps none in that case and the bound sockets would otherwise hit the TUN routes.

To check a running setup, use `scripts/tun-check.sh`, then `scripts/tun-check.sh after` once Sluice
has stopped. `scripts/tun-diag.sh` shows how the kernel routes bound sockets. Verified on macOS:
TCP, UDP, fake-IP DNS, rules, and cleanup.

If the Mac has an IPv6 default route, IPv6 is captured as well (`::/1` and `8000::/1`). Fake-IP DNS still answers AAAA queries empty, so domain names use IPv4, while apps that connect to IPv6 addresses directly go through Sluice instead of around it.

Native protocol configuration, chain capabilities, Network Extension behavior and validation limits are documented in the
[user guide](docs/user-guide.md). Build and signing instructions are in the
[release guide](docs/release.md#network-extension-构建与签名). See the
[compatibility limits](docs/user-guide.md#10-兼容范围与未实现功能) for remaining gaps.

## IPv6 and ordered proxy chains

The homepage IPv6 address tile switch saves `[General] ipv6 = true|false`
with the current profile. Enabled is the default. Disabled suppresses Sluice AAAA
answers and local IPv6 outbound sockets; it does not change macOS network settings.
When macOS has an IPv6 default route, enhanced mode also captures direct IPv6
connections through the TUN. Remote proxy servers may resolve domain targets themselves.

Create reusable **链路节点 / chain nodes** on the homepage or Nodes page. Drag
concrete nodes from any subscriptions into entry → intermediate → exit order.
Saving does not change the default route or routing mode. Select the chain node
as one member of a manual, URL-test, fallback or load-balance strategy group.
The strategy editor has no chain type. The wire configuration uses the existing
internal relay representation, for example:

```ini
[Proxy Group]
Chain = relay, EntryNode, ExitNode
Proxy = select, Chain, DIRECT
[Rule]
FINAL,Proxy
```

Chains support TCP with SOCKS5 (including TLS), HTTP CONNECT, HTTPS CONNECT,
Shadowsocks, Trojan, AnyTLS, VLESS and VMess hops. SOCKS5 and CONNECT nodes support
optional username/password authentication. TLS verifies certificates by default.
Chains now establish TCP and UDP paths recursively for all implemented protocols. A hop must support the transport needed by the next hop; HTTP CONNECT and SSH have no standard UDP relay. Hysteria2, Hysteria v1, TUIC and WireGuard can run after a UDP-capable prefix. See the [protocol matrix](docs/user-guide.md#协议与链式能力) for option limits and validation status.

The homepage detects IPv4 and IPv6 exit addresses independently through the selected
default outbound, racing ipify (`api.ipify.org` / `api6.ipify.org`) and ident.me
(`4.ident.me` / `6.ident.me`). Location
and ISP details come from `ipwho.is` over HTTPS, using `lang=zh-CN` in Chinese mode
and `lang=en` in English mode. Chinese mode shows simplified Chinese: province and city for
mainland China, Hong Kong, Macau and Taiwan; elsewhere only the state/province (omitted when it
has no Chinese name, and for city-states). Outside China, region names are resolved by country
and ISO subdivision code against a compact offline table (412 names across 30 country/region
codes, about 10.3 KiB of name data). All 50 US states and DC use the complete mainland Chinese name list,
so provider translations such as 麻薩諸塞州 or even English region names cannot override them.
Reviewed overrides fill popular exit regions, including Seoul, Bangkok, Île-de-France,
Stockholm and Uusimaa. The local table keeps US/JP and reviewed popular exits; generation
checks complete pinned-snapshot coverage for US, JP, KR, CA, AU, NZ, DE, SE, FI and NO.
It also corrects source errors such as 琦玉县 → 埼玉县 and preserves 阪 in 大阪 during conversion.
Local names are capped at 512 entries / 24 KiB of UTF-8 JSON data, with no translation model or SDK.
For a region outside that table, an existing Chinese provider name is retained. Otherwise Chinese
mode asynchronously translates its English name with country context through the HTTPS
[MyMemory API](https://mymemory.translated.net/doc/spec.php), without delaying IP display.
Only the place/country names are included in translation requests, not the detected IP, ISP or policy.
Translations follow macOS network settings and have a six-second resource timeout; failed
requests retain existing IP details. MyMemory has an anonymous character quota; detected quota
exhaustion backs off for one hour, other failures for fifteen minutes per name.
Successful names are cached for 90 days in `~/Library/Caches/Sluice/ip-region-translations-v1.json`,
limited to 128 entries / 64 KiB. The cache is created at runtime and is not bundled with the app.
See [data sources and regeneration](resources/README.md) for the exact coverage and license.
English mode preserves the provider's region and city text. Country/region flags use the returned ISO code.
It also lists local addresses with their actual Wi-Fi/Ethernet interface type;
BSD identifiers such as `en0` are available in the interface tooltip. Results
are cached for five minutes, refreshed when the selected route or network addresses
change, and can be refreshed manually. Lookup errors are shown without changing
routing or starting the proxy service.

Settings → App Visibility controls the menu bar status item and Dock icon immediately.
Both are enabled by default. Hiding the last visible entry automatically shows the
other, so a running proxy always has an accessible app entry. Preferences persist
across launches; hiding either icon does not stop the proxy service.

The homepage has a dedicated proxy-chain card and editor. Choose explicit nodes
across subscriptions, drag rows using their left handle to order entry → intermediate
→ exit, then save or save and enable. Enabling uses the chain as the default exit;
disabling restores the previous default and retains the saved chain. Specific rules
keep their own configured policies. Standard proxy nodes can be imported from YAML or `socks5://`, `http://`, `https://` share links, or native `[Proxy]` lines.

A failed service cannot hide a successful detection. Failed lookups retry
after 30 seconds while successful results stay cached for five minutes. Refresh errors
on the same route retain the previous address, marked as a previous result. Standalone
DIRECT checks bind their probe sockets to the default interface and exclude fake-IP
DNS, avoiding re-entry into an already running Sluice tunnel. No OS settings change.

## Documentation

- [User guide](docs/user-guide.md): configuration, protocols, usage and compatibility limits.
- [Privileged helper](docs/helper.md): installation, security and troubleshooting.
- [Release guide](docs/release.md): builds, signing, notarization and publishing.
- [Server deployment](deploy/README.md#production-data-disk) covers storage for installers, build caches and release archives, along with [TCP tuning for installer downloads](deploy/README.md#installer-download-throughput).
- [Test matrix](docs/test-matrix.md): test coverage and validation boundaries.
- [Design language](docs/design-language.md): interface conventions.

Update these existing documents as behavior changes. Consolidate related material and avoid
creating dated per-change reports; create a separate document only for content that needs
independent maintenance.
