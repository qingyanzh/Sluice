# Sluice

Rule-based network proxy (command-line core and macOS TUN mode).

The current stable release is 2.1.8. Source development is preparing 2.1.9; it has not been released. Installers are available from [the official download page](https://sluice.top/download.html). The macOS app uses ad-hoc signing and has not yet been notarized by Apple.

Server deployments do only what changed since the last release: app-only and website-only updates never rebuild or restart services; see [deployment](deploy/README.md#updates).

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
- Outbound: DIRECT, REJECT, SOCKS5/SOCKS5-TLS, HTTP/HTTPS/HTTP2 CONNECT, SSH, TUIC v5, WireGuard, Snell (including v5 QUIC and reusable TCP), TrustTunnel (HTTP/2 or HTTP/3), MASQUE (HTTP/2 or HTTP/3 CONNECT-IP, dynamic addresses and mTLS), Shadowsocks, Trojan, AnyTLS, VLESS (including REALITY and Vision), VMess (AEAD and legacy, including none/zero body modes), Hysteria2 (including Salamander and port hopping through UDP-capable relay prefixes), Hysteria v1 (protocol 3: auth, xplus obfuscation, port hopping; `protocol: udp` only; both Hysteria versions support Brutal congestion control), juicity, and mieru (TCP transport). sing-mux (smux and h2mux sessions with padding) multiplexes Shadowsocks, Trojan, VLESS and VMess. Exact parameters and supported combinations are defined in `src/config.rs`.
- Native `h2` flags and YAML `h2-opts` are strictly typed; unused nested options follow the existing mihomo compatibility report.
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
- Early process-owner results are scoped to transport, client address and peer port. New sockets invalidate old entries before lookup, obsolete completions are ignored, and the cache and background prefetch concurrency are bounded.
- More rules: PROCESS-NAME (owning process of the client socket, via libproc; in TUN mode other users' processes are read through the helper's root `netops`), DST-PORT (`443`, `8000-9000`, `>1024`), IN-PORT, SRC-IP, PROTOCOL (TCP/UDP/HTTP/HTTPS/QUIC), URL-REGEX (full URL for plain HTTP through the HTTP inbound, `https://host/` for CONNECT), IP-ASN (needs `asn-db`, e.g. GeoLite2-ASN.mmdb), and logical `AND,((DOMAIN,a.com),(DST-PORT,443)),Proxy` / `OR` / `NOT`. All of these also work inside RULE-SET files
- Input validation bounds logical rules to 64 nested levels, rejects overflowing Hysteria bandwidth settings and imported server names with configuration separators, and safely decodes Unicode module arguments. Reload comparisons include policies and matching flags. Malformed API paths return 404; API and event strings share JSON escaping.
- Network recovery discards stale egress probes after a network change, inspects TLS hellos buffered with CONNECT, restores forwarding after failed gateway setup, and validates the fake-IP range at every tunnel entry point. DNS recovery checks file ownership/type/permissions, rejects symlinks and hard links, caps reads at 1 MiB, and publishes journals without overwriting public paths. Helper staging rejects cores over 512 MiB or files that change size while copied.
- Embedded tunnel shutdown remains in a stopping state until the worker joins, so a replacement cannot overlap cleanup; concurrent stop calls wait and embedded shutdown requests do not signal the host process. QUIC relay pollers register wakeups under the close-state lock and invoke wakers after releasing it.
- Stream cleanup cancels workers and releases silent peers for Shadowsocks, ShadowsocksR, VMess, mieru, Snell, Vision, ShadowTLS, simple-obfs, mux.cool, HTTP Upgrade, HTTP/2 and HTTP/3 CONNECT, and sing-mux. Closed mux streams also release their registrations; oversized remote error messages are rejected.
- WebSocket data and Pong frames flush their underlying transport before waiting for more input, so short requests and heartbeats do not remain buffered on TLS or relay connections.
- AnyTLS padding is bounded to 65,535 scheme bytes, 128 sizes and 256 KiB of planned writes per packet; invalid server updates retain the previous scheme. Hysteria v1/v2 UDP reassembly keeps at most 128 partial packets for 10 seconds, with at most 65,535 payload bytes each, checks fragment addresses/counts and live sessions, and drops packets whole if they cannot fit in 255 fragments. Hysteria2 consumes complete TCP response messages with bounded previews, rejects truncated padding and closes dead UDP associations.
- Automatic abnormal-core-exit reports carry status and a redacted reason, with no routing logs. Crash-file reads are bounded to 2 MiB and reject links/pipes; scanning runs off the UI thread. Malformed Mach-O UUID offsets and undersized commands are rejected.
- Diagnostics redact supported protocol endpoints, global node-library and independent subscription hosts, and escaped quoted secrets. Exports use the profile owner's cache, and oversized log writes rotate in bounded chunks. Debug transport logs correlate gRPC message counts and SOCKS UDP delivery results without logging packet contents or credentials. A full script store still permits replacement and deletion without allocating missing scopes.
- macOS reliability: child logs preserve split UTF-8 characters; exit-region checks discard results after profile/core changes; detail resizing follows the drag origin; open menus update row renderers, actions, widths and section titles. Guard presets update team-only guards and retired Team IDs, and vendor prefixes match complete bundle components. cURL exports quote custom methods; token totals ignore negative counters and saturate on overflow. Provider and persisted subscription traffic totals also saturate; activity counters sum without integer overflow, and hidden activity pages pause IP lookups; zero-seat licences block use, and stale licence/deactivation responses cannot overwrite a newer login.
- Subscription previews stay associated with the URL/User-Agent that was submitted. Hidden status marks pause pulsing, and pane sizing rejects non-finite stored or dragged values.
- Guard, module and script status refreshes discard responses from an obsolete core or profile; guard refreshes also reject older overlapping requests. Guard announcement and app lookup caches are bounded, refusal counters saturate, and invalid CIDR prefixes cannot appear verified in the UI.
- Config form validation rejects individual LF/CR, CRLF and Unicode line separators before inserting values into configuration text; module names cannot turn into comments or section headings.
- Update progress clamps invalid fractions and saturates byte counters; cancellation clears the callback before invoking it so synchronous follow-up callbacks survive.
- Account extension pipes use cancellable, deadline-bound nonblocking reads and writes, bound request/response frames to 4 MiB, suppress SIGPIPE and reap terminated workers.
- Server correctness: sign-ins reserve seats, trial use and sessions atomically and recheck the verified key; key computation uses bounded workers and queues even during cancellation. Payment/refund state and an append-only entitlement ledger commit together; refunds work in any order and preserve later admin edits. Ambiguous legacy orders are marked for manual review. Explicit guard decisions survive seed updates, report downloads encode filenames safely, and compatibility totals ignore negative counters and saturate. Scheduled maintenance expires visit identifiers and guard details even without new submissions. API body reception has a total deadline, including trickling uploads. See [server details](server/README.md).
- `GET /v1/connections` lists recent routing decisions (with `process` when a PROCESS-NAME rule looked it up); `/v1/route` accepts `process=`, `src=` and `proto=`
- `GET /v1/connections/active` lists live TCP connections and routed UDP/QUIC flows, including per-flow bytes and rates; closing a flow through the API ends it.
- Rule sets: `RULE-SET,<url|file>,Policy` (text rule lists) and `DOMAIN-SET,<url|file>,Policy` (domain lists, `.example.com` = with subdomains; YAML `payload:` lists also accepted). Binary `MRS-SET` and `SRS-SET` lists bound decompression and expanded names; MRS uses linear parent storage, caps names at 1024 bytes, matches domain case insensitively and rejects incomplete tries or trailing data. Remote lists are cached in the profile owner's `~/Library/Caches/Sluice` and refreshed every `rule-set-update-interval` seconds (default 86400). In the app, the rule editor offers a menu of common public rule sets (AI services, streaming, social, platforms, ads and local network, from blackmatrix7/ios_rule_script) that fills in the address.
- Ordinary cores, helper cores and Packet Tunnel builds use the same cache selected by profile ownership, independent of process HOME or root identity. Cache writes use private, owner-readable files and publish only after the complete resource/configuration build succeeds; failure, cancellation and superseded refreshes retain the previous bytes. Blank or notice-only remote subscription responses cannot replace old nodes. Startup uses valid cached remote resources immediately. Subscription download failures include a redacted cause in logs, even before the API is ready. Cold downloads share a 15-second budget; unfinished resources refresh after API readiness through the active route. Until loaded, missing rules are inactive and empty proxy groups reject traffic.
- Subscriptions: `[Subscription]` lines `Name = policy-path=<url|file>, policy-regex-filter=<regex>, update-interval=86400`, used by groups through `use=Name`, import supported share links (`ss://`, `ssr://`, `vmess://`, `vless://`, `trojan://`, `anytls://`, `hysteria2://`/`hy2://`, `hysteria://`, `tuic://`, `juicity://`, `wireguard://`/`wg://`, `snell://`, `ssh://`, and `socks5://`/`http(s)://` proxies), INI proxy lines, YAML (`proxies:`), or sing-box JSON (`outbounds`). Unsupported entries are skipped and reported; Vision and Hysteria2 port hopping are supported when their parameters are valid.
- Profiles and the node library: subscriptions, manually added nodes and relay chains live in one **node library** (`nodes.library` next to the profiles, written by the app), shared by every profile and shown grouped by subscription on the Nodes page; a profile holds its groups, rules and device settings. The policy editor lists global subscriptions and tracks SCRIPT rule references during rename/removal. Policy graphs avoid repeated diamond-path traversal, and relay path previews have a display budget. Library saves recheck the original text after validation and reject stale editor writes or profile changes. Library names are unique across the library and every profile's groups; a clash fails the load and names both. Profiles reference nodes as `@Subscription/Node`, whole subscriptions as `use=Subscription`, manual nodes and chains by name, and every node as `use=*`. Library chains are `relay` groups whose hops are all nodes. The sidebar shows the current profile as **Custom** or **Smart · Managed**. **New profile** makes a **custom profile** (default) — blank (`默认出口 = select, use=*` and `FINAL,默认出口`) or starting from a copy of Sluice's rules — or a **smart profile** for beginners: groups and rules from a built-in Sluice template (`sluice:template/smart-cn` or `smart-global`, a `[Subscription]` with `template=true`) regenerated on every load, over every node or a chosen `[Node Scope]` (`subscription = Name`, `node = kind|server|port`, `node = Name`) — regions from confirmed exits or node names (only regions with nodes are shown, high-rate nodes stay out of automatic selection), groups by what the traffic needs from its exit: 默认出口, AI (a `smart` group that keeps one non-Hong Kong exit per site), streaming (YouTube's QUIC refused so it uses TCP), social (Telegram's domains and IP ranges, X, Meta, Discord), ad blocking (off by default), 回国 in `smart-global` (mainland sites direct or through a mainland node), and in `smart-cn` mainland sites plus Apple, Microsoft and Steam downloads direct. Both templates are generated from `scripts/templates.py`. Templates are published independently of app releases at `https://sluice.top/downloads/templates/` and checked every 6 hours; one is used only when signed with the release key, unchanged, compatible, limited to groups and rules, and not older than the built-in copy or the version already accepted (`# sluice-template-version:`), and it can be rolled out gradually (`# sluice-template-rollout: <percent>`); renamed groups carry saved choices (`# sluice-template-renames:`). Smart profiles read the signed GeoSite copy published with the templates (`sluice:geosite`), falling back to the public database. `scripts/publish-templates.sh` checks routes for known hosts against that database (`scripts/check-templates.py`) before signing. **Cancel management** (`sluice detach-profile`) turns a smart profile into a custom one. `sluice smart-profile <base.conf> <smart-cn|smart-global>` prints one. **Confirm exit regions** on the nodes page looks up each node's exit through it (on request only, rechecked weekly) and stores the region by server in `<profile>.conf.node-regions.json`.
- Importing takes nodes only, whatever the input: share links, proxy lines, Clash/mihomo YAML (`proxies` and the nodes of `proxy-providers`), Surge and sing-box JSON. Groups, rules, DNS and other settings of another client's configuration are not imported; following an external configuration's groups and rules (`import-groups=true` on a non-Sluice source) fails to load with a prompt to convert it in the app. `dialer-proxy` becomes a relay chain; a dialer that is one of the source's groups skips that node with a reason. `sluice import-nodes <file|->` prints the library lines, chains and skipped entries as JSON. On first launch after upgrading, the app moves every profile's subscriptions, manual nodes and chains into the node library, converts profiles that followed an external source into custom ones from their last download (or marks them **Needs attention**), checks each with the core, stages profile and selection changes together with rollback on write failure, preserves original filters if nodes cannot be resolved, backs everything up and offers **Restore to before the upgrade** for 30 days. Node choices are also remembered by server, so a node the provider renames stays chosen. VMess/VLESS ids that are plain text map to UUIDs as Xray and mihomo do, and VMess `network: http` (HTTP header camouflage over TCP) is supported as `http-header=true`. AnyTLS custom padding, each node's UDP policy, WebSocket authentication headers, and quoted credentials are preserved.
- Clash Shadowsocks nodes can include `client-fingerprint` when their transport does not use it, including plain Shadowsocks, simple-obfs and v2ray-plugin. WebSocket nodes accept legacy `ws-path`/`ws-headers` alongside `ws-opts` when their values agree. Performance-only node options are left out without dropping the node; options that change encryption, TLS, transport or routing skip the node with a reason. Load balancing supports `consistent-hashing`, `round-robin` and `sticky-sessions`; `default-selected` becomes a manual group's initial choice. TLS ALPN options and UDP disabling survive native export.
- Groups can flatten multiple subscriptions with `use=Airport-A|Airport-B`, optionally filter dynamic nodes with `node-filter="HK|JP"`, `node-exclude-filter` and `node-exclude-type`, or pin individual nodes by source-scoped references such as `@Airport-A/HK`. `sluice nodes <config>` lists references without credentials. Hand-written `[Subscription]`/`[Proxy]` sections and old `policy-path` groups in a profile still load alongside the library. Removed pinned nodes are skipped; empty groups reject traffic. A library subscription that cannot be downloaded is that subscription's error only. Downloads are cached by address and User-Agent per user.
- Subscriptions provide nodes plus usage and expiry (`subscription-userinfo`) only; every library subscription updates in the background on its own interval. Each update records added and removed nodes (`change` in `GET /v1/subscriptions`) and the entries it could not use (`skipped`: name, reason and a report key such as `node-type:sudoku`; the subscription card lists them, and only the keys and counts are uploaded); `POST /v1/subscriptions/update` downloads every source now, and the app notifies on changes. `sluice catalog <config>` inspects nodes/groups with no listeners, `sluice check --structure <config>` checks a profile with the node library without downloading, and `sluice probe <config> <node> [url]` measures one outbound without starting proxy/TUN services. Profile switches restore the target profile's own saved choices rather than carrying choices between identically named groups.
- JavaScript scripting: `[Script]` HTTP request/response, rule (`SCRIPT,name,policy`), Host DNS (`script:name`), event and cron scripts run in two bounded QuickJS workers with fresh contexts, time and memory limits, routed `$httpClient`, scoped persistent storage and per-request execution records (`GET /v1/scripts`). `[General] scripting=false` disables execution; cron scripts can be run through `POST /v1/scripts/<name>/run`, and notifications are buffered for `/v1/events` and `/v1/scripts/notifications`. See [script usage and limits](docs/user-guide.md#javascript-脚本).
- Modules: `[Module]` lines (`Name = path or URL, enabled=false, argument="k=v&k=v"`) layer Surge-style `.sgmodule` files on a profile when it loads: their scripts, rules, rewrites, Map Local and hosts come before the profile's own (modules listed first win), `[MITM] hostname` and portable `[General]` keys may use `%APPEND%`/`%INSERT%`, and `{{{argument}}}` placeholders, `#!system` and `#!requirement` are honoured. Modules cannot add nodes, groups, listeners or the CA, and their rules may use only the profile's policies. A module that cannot be read or does not fit is skipped on its own at load time (`GET /v1/modules`); a strict check refuses one whose content is wrong. The rules page has Modules and Scripts tabs; scripts show source hashes, triggers and execution errors, with enable switches and a cron Run action. Script notifications appear in the app event strip and system notifications. `sluice module-preview` reads one.
- Scripts run in a `sluice script-worker` child of the CLI or helper core: it gives up root for the profile owner and enters the macOS pure-computation sandbox (no files, no network); storage, notifications, `$httpClient` and policy queries go back over its pipes. A crashed or stuck worker is replaced; the Network Extension, or a system that refuses the sandbox, runs scripts in the core as before.
- Module lines Sluice does not read (other clients' rule, script or rewrite types), rules for policies the profile lacks and settings a module may not change are ignored one by one and listed on the module card; the rest of the module applies. `REJECT-DROP`, `REJECT-TINYGIF` and `REJECT-NO-DROP` act as `REJECT`.
- URL rewrites can answer a rejected request with an empty response: `reject` (404), `reject-200`, `reject-img` (1×1 GIF), `reject-dict` (`{}`) and `reject-array` (`[]`).
- Proxy nodes accept `interface=` (with `allow-other-interface`, `dns-follow-interface`) to pin their own connections to an interface, and `block-quic=true` to refuse QUIC through them so browsers fall back to TCP at once. Encrypted DNS also accepts DoH over HTTP/3 (`h3://host/path`).
- While Sluice holds the system proxy, local and private destinations (`localhost`, `*.local`, plain host names, RFC 1918, link-local, CGNAT and IPv6 ULA/link-local) are added to the proxy exceptions after the user's own; turning the proxy off restores the list.
- `sluice://` links (Shortcuts' Open URLs, `open`, other apps) show pages and switch the system proxy, enhanced mode, outbound mode, profile and selected node, reload, test and update subscriptions. Anything but showing a page asks first unless Settings → General allows links to control Sluice. The proxy-service page lists LAN devices seen through sharing or gateway mode, with names, MAC addresses, requests and traffic.
- Every control API endpoint needs the per-port token (`api-token-<port>`, readable only by the profile owner) except `GET`/`HEAD /v1/status`, which then report readiness only: recent requests, DNS answers and the event stream are a browsing history. Requests with an `Origin` header or a non-local `Host` are refused.
- `sluice mitm gen-ca` writes the CA through owner-only staging files renamed into place (a `--force` replacement never keeps an old key's looser mode, and links are replaced, not followed); a CA key readable by other users is reported in the log and the core's capability states. `sluice://` links that would lower protection (proxy or enhanced mode off, direct mode) always ask.
- Profile history: each save keeps the replaced version under `.history/<profile>/` (50 per profile, owner-only), with a diff and a checked restore on the profile page. Profile bundles export every profile, the node library and node choices to one zip (no CA key); restoring checks every bundled profile with `sluice check --structure`, rechecks current and incoming files for concurrent edits, preserves an independent `.backup-<UUID>`, then replaces the set. Copy/delete operations restore configuration and selection sidecars together after write failures. Target-sidecar conflicts are rejected; rollback failures remain explicit and never remove the independent restore backup.
- `GET /v1/trace` and the request menu's “路由追踪…” show what decides one request: outbound mode, the rule and its position, egress guard, the group chain, the node's server, decryption, and for a URL the rewrite, local map and scripts. Node details show 24-hour availability, with 14 days of daily availability and latency from the results the app received. A LAN device can be routed on its own with one `SRC-IP` rule from the proxy-service page.
- The policy page folds groups by profile and subscription source, with read-only previews for inactive profiles, default egress chains and rule/group references. Create a group using multiple sources, set a default or attach a domain/process rule.

- Smart templates provide separate AI and TikTok node choices with shared exit-region exclusions. Confirmed regions take precedence over name guesses; empty eligible sets reject instead of falling back to an unrestricted group. These filters do not guarantee service availability or replace Egress Guard.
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
`sudo security add-trusted-cert ...` command it prints. The core reads it from the
profile owner's home, so the enhanced-mode core finds the same file; `~/` in
`ca-cert` / `ca-key` is that home and relative paths are the profile's folder. Then:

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

When the app first adds a broad wildcard (`*`, `*.com`) to `hostname`, it writes
visible exclusions for common API domains in front of it (`-*.anthropic.com`,
`-*.openai.com`, `-github.com`, `-registry.npmjs.org`, …): CLI tools check their own root
lists, not the keychain. They are ordinary entries you can delete; the core has no hidden list.

Decryption covers the HTTP and SOCKS5 inbounds and enhanced mode. Rewrites also apply to
plain HTTP. Each decrypted request is routed separately, so URL-REGEX rules see the full
`https://` URL. In `/v1/connections` these requests show up with `url` and `"mitm": true`.
Enhanced mode also decrypts HTTP/3 over QUIC v1 for matched hosts, sharing the same CA,
rewrites and per-request routing. Bounded ClientHello/Initial inspection supports SNI
matching for real-IP destinations; unmatched flows retain their original bytes.
ECH-hidden SNI and native QUIC v2 termination remain outside this support.

## macOS app

Node source summaries keep their node count, health totals and subscription quota readable
in narrow windows by moving the details onto separate rows. Unbundled development builds
use Chinese derived labels unless the app's English translation resources are available.

Dialog text fields, multiline inputs and selectors share a quiet cool-grey surface in light
and dark mode. Hover strengthens the edge, keyboard focus uses a sapphire outline, and
disabled controls dim consistently. Field-specific validation keeps its explanation and
marks the affected input.

Toolbar actions show icons and titles when the row has room and collapse to icons in narrow windows. All app-provided hover help, including informational labels and native log cells, shows its complete text after 1.5 seconds of continuous hover on the shared floating surface. Help follows the app’s light and dark palette, keeps short text on one line, wraps longer text within 380 pt, and stays on screen. Leaving, clicking, scrolling, switching windows or removing the control cancels both pending and visible help. The panel draws text at an explicit size without hosting-controller constraint feedback. It does not shift adjacent controls or intercept clicks.

The license sync action shows progress in its icon area while keeping its title upright
and its layout stable, including when the settings page opens during background synchronization.

Crash scanning ignores legacy core panic files that record only a closed stdout/stderr pipe. Panic uploads preserve the core version recorded in the file and summarize the actual panic reason.

The macOS app collects routine status, warnings, errors, helper/authorization prompts and background update notices in the toolbar's Events popover. It shows severity, timestamps, expandable details, recovery actions and an unread count; up to 100 events are kept for the current run, with recent duplicates merged and a clear-all action. Only urgent network rollback or shutdown failures retain an automatic error sheet. User-requested confirmations, sign-in, update flows and macOS permission prompts remain interactive. Crash-report consent is requested through an event; nothing is uploaded until the user selects Send or has previously enabled automatic reports.

Event titles, reasons and codes also go to `~/Library/Logs/Sluice/events.log`, with one rotated file at 1 MiB; expandable raw details stay in memory. Helper repair shares one installer across startup, settings and takeover, waits for the installed helper to answer, then retries the waiting operations. Only macOS asks for an administrator password; a separate app dialog is reserved for approval in System Settings.

The request table resizes its columns with the window and hides secondary columns when space is short; selecting a request still shows every field in its detail panel. Request rows reuse unchanged objects to keep continuously refreshed lists from retaining full copies of every row. App typography, cards, sidebars and dialogs use a shared, tighter desktop scale.

The web admin console has seven destinations: Inbox, Orders, Customers (including Macs), Feedback, Guard list, Analytics and System. It supports triage queues, searchable customer histories, sortable lists, batch actions, exports and keyboard navigation in Chinese and English. Its scripts and styles are isolated from the public website.

Before enabling enhanced mode, the app checks the configured fake-IP TUN address against existing interfaces. A collision preserves the working core, configuration and network settings and offers Use System Proxy in Events. Release the other proxy's TUN before retrying enhanced mode; changing the subnet alone does not coordinate competing default routes.

The macOS diagnostics export shows the saved file with a Finder shortcut and a dismiss button; dismissing the notice keeps the ZIP file.

Automatic startup shares the manual takeover queue, so a later click replaces the pending mode. Control API requests retry once after a 401 only when the local credential has rotated; missing or rejected credentials show a recovery hint.

When macOS is updating network preferences, the helper retries the system proxy lock for up to 2.5 seconds of backoff. If the lock stays busy, the app reports that macOS is still updating its settings and rolls back any earlier steps in the switch.

Only the application's root state instance enables startup process reconciliation and owns the license-expiry callback. State models created by tests or previews do not discover or stop an existing core, even when their profile uses the same control API port as the running app.

Profile switches use existing caches immediately and refresh expired resources in the background; restart validation uses `check --cached`. Probe failures remain in logs and per-node results without a modal popup, and profile switching invalidates obsolete group tests. Helper installation prompts stay deduplicated until installation and readiness checks finish. Profile switches and manual reloads allow up to 120 seconds for subscriptions and rule sets to load. Reloads and background refreshes retain the live configuration when a subscription fails without a usable cache; an explicitly empty subscription can still remove nodes. Feedback summaries and descriptions redact links and credentials before upload. Diagnostic bundles include the current and previous redacted Helper core logs. A Helper request timeout ends only that request and retains the connection that owns the core; unknown root-core exit codes are reported as unknown.

Sleep and wake recovery stays quiet until the proxy recovers, including slow Wi-Fi/DHCP recovery and retry backoff. Background recovery failures and ordinary action errors stay in the Events popover, without opening the main window.

The app waits for the control API to confirm startup before enabling the system proxy. After wake, it gives the network time to settle and retries silently if Enhanced Mode still has no default route.

Diagnostic feedback accepts up to five optional images or files. User-selected files are sent as provided alongside the redacted diagnostics. The original attachments and the final ZIP each have an 8 MB limit.

Official releases contain only Apple Silicon and Intel DMGs, selected for the Mac's hardware, including Intel builds running under Rosetta. Universal installers are no longer built or published. The legacy feed has no installer entries; very old clients without architecture selection need one manual installation from the download page. Custom feeds are preserved. See [release instructions](docs/release.md) for the two signed feeds and deployment cache reuse.

`scripts/build-app.sh` builds `dist/Sluice.app`, a SwiftUI app with the core embedded. Normal mode
runs the core as a child process; enhanced mode uses a privileged helper. The app controls both
through the loopback control API, so the config needs `api-listen`.

The main window's sidebar holds only the everyday pages, in three groups:

- **Overview (概览)**: **Activity** (running state, live traffic, start/stop, listen addresses;
  subscription traffic for the subscriptions the current profile's groups use, expired or nearly
  used up first; live traffic columns share the card width and the footer wraps in narrow cards), **Requests** (recent routing decisions and live connections with filtering;
  up to 2000 records kept across core restarts; route trace, HTTP details, new rule from a
  request) and **Logs** (core output; long lines scroll horizontally while following new lines).
- **Proxy (代理)**: **Policy** (routing mode, groups, latency and health checks, the reference
  flow window), **Nodes** (the node library: subscriptions, manual nodes and chains; add
  subscriptions, pasted nodes or files; usage and expiry), **Rules** (the ordered rule list, first
  match wins) and **Egress Guard** (see below).
- **Extensions (扩展)**: **Account switching** (ChatGPT and Claude accounts, token usage with a compact headline total). Token attribution survives log rereads and restarts; new CLI usage is not attributed from the login observed later. Codex uses the logged workspace and Claude desktop uses the account timeline. Disabling account switching cancels owned restore and delayed log tasks before further side effects.

The profile switcher at the top opens the **Profile** page (edit the file; changes are validated
with `sluice check` before saving and applied by hot reload; history and bundles). The bottom rows
open the **Advanced configuration** window (rule sets, modules, scripts, rewrites and decryption,
DNS settings, proxy services: listen ports, LAN sharing and gateway mode), the **Panel** window
(requests, traffic, policies, the DNS cache and MITM settings; it stays open when the main window closes) and the **Settings** window (system proxy and enhanced-mode takeover,
helper status, launch at login, app visibility, appearance, desktop cards). The search button
(⌘K) opens the command palette.

DNS settings edit the active profile's plain/encrypted/bootstrap DNS, fallback and outbound
options, IPv6 answers, fake-IP range, Host entries and structured DNS rules. Rewrites and
decryption edit MITM, URL/header/body rewrites and local mappings through forms. Saves use core
validation and reject stale profile snapshots; unknown lines are preserved.

- **Account switching › ChatGPT Accounts**: install, disable, update or remove the separate ChatGPT desktop account extension.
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
  Countdowns update every minute using the current time, rather than the start of the minute, so a fresh five-hour window does not gain an extra minute. Hovering shows the exact reset date. Past reset times show a waiting status until refreshed.
  When only one account extension is enabled, its medium desktop card shows the full account row and two quota bars side by side; the large card stacks full-width quota bars above the token totals.
  Actions use visible text labels. The More menu holds rename and remove actions.
  Installed-extension settings are collapsed by default.
  It leaves conversations, databases and configuration untouched; cross-account continuation
  and cloud history availability still depend on the desktop app. Quota checks never rotate tokens;
  expired authorizations require another official login. The download feed must be published
  separately; developers can install the signed extension executable from a file. See the
  [user guide](docs/user-guide.md#chatgpt账号管理) and [extension release steps](docs/release.md#codex-账号扩展的独立发布).
- **Account switching › Claude Accounts**: download and install the separate Claude account extension, then add account cards and sign in through the existing Claude desktop app.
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
- **Egress Guard**: name the exit IPs a service such as ChatGPT or Claude must use. By default the guard only watches: traffic keeps the path your rules and outbound mode give it, and is let through only when the chosen node's measured exit is in range (`mode=route` instead sends it through a group of your choice). Its apps and domains then only go through nodes whose measured exit is in range (checked three times through each node against the service's own edge, and never this Mac's own address); everything else is rejected, whatever the rules or outbound mode say. Strict mode (the default) adds a kill switch so guarded traffic cannot leave while Sluice is stopped or crashed: a pf anchor on the helper backend that lets user traffic out only through the utun of the core the helper launched (read from that process's own utun control socket, dropped when it exits; never by address, since other apps' tunnels share 198.18.0.0/15), `includeAllNetworks` on the Network Extension. Only the user lifts it (stopping Sluice, switching to the system proxy or off, turning strict mode or the kill switch off, quitting with release); a failed attempt to turn on enhanced mode keeps it on, or turns it on, rather than letting guarded apps out with the Mac's own address. The helper's kill switch preserves IPv4 and IPv6 loopback communication, including desktop sign-in callbacks and local app backends. Any app can be guarded in one click from the running apps; a "Mail and Safari web content" guard covers tracking pixels and links in mail (WebKit's network process, ports 80/443 only). Guarded names default to local fake-IP answers; opt-in ECH retrieves sanitized HTTPS records through their verified proxy exit, apps' own DNS-over-HTTPS/TLS is refused in strict mode, and WireGuard/MASQUE nodes resolve guarded names through the node. Updates preserve an already engaged kill switch during installation and relaunch; ordinary quit defaults to keeping it, with explicit release still available. The Claude / Duet preset shares one guard and exit for Claude and Duet's web entry at claude.ai. The Meta Muse preset recognizes the installed Muse desktop app (`com.meta.endo`) and its system icon, and includes Meta account sign-in, Facebook/Instagram login and shared Meta resources. STUN/TURN protection rejects direct address discovery from native and unidentified apps too, covers standard TCP ports and inspected TCP headers, and checks later UDP datagrams in cached flows. DNS bootstrap may still use the physical network; explicit DIRECT rules, nonstandard encrypted protocols and device location permissions are outside a blanket anonymity guarantee. Configured in `[Egress Guard]`; see the [user guide](docs/user-guide.md#出口守护).
- **Profile node scope**: global outbound candidates follow the same resolved scope as `use=*`. An explicit empty `[Node Scope]` stays empty; only an absent section means every node. Stopped previews and the running API both discard out-of-scope saved global choices. Explicit rules and policy references remain valid, and the shared node library is preserved.
- **Privacy and protocol compatibility**: `ech=true` obtains name-preserving HTTPS records through the service's verified exit, strips real address hints and fails closed; HTTPS decryption and unsupported alias/alternate-target records fall back without ECH.
  Guarded UDP is independently checked with three STUN associations, must match the fresh TCP exit, and keeps the same address family for every packet. Choose `udp=quic` for QUIC on UDP/443, `udp=allow` for other UDP, or the unchanged default of blocking UDP.
  Static node support, configuration permission and measured UDP exits are shown separately in Egress Guard and route traces. Stream-only relay prefixes remain usable when a later node encapsulates UDP over TCP; explicit per-node UDP bans still apply to the whole chain.
  TCP fingerprinting and physical latency belong to the exit path; browser fingerprints, site storage and logged-in identity remain under browser/site control.
- **Keeping the proxy**: while the system proxy or enhanced mode is on, Sluice takes the system proxy back the moment another program changes it (a PAC file or auto-discovery counts too), at most once a second and never after a pause, and the core points its tunnel routes back every 4 s when another VPN lays its own over them, naming the program from its utun control socket. If the app crashes or is force-quit, the helper keeps the enhanced-mode core, its routes, DNS, kill switch and system proxy running; the relaunched app adopts that core instead of restarting it. A core that exits on its own is restarted in the same mode while the system proxy still points at Sluice.
- **Network availability**: distinguishes a disconnected link from connected Wi-Fi with unusable internet or proxy. Bounded HTTPS checks use the running Sluice HTTP listener, or retain system routing while stopped. Two failed rounds show one persistent network notice; retries stay quiet. Guard check failures fold into “Waiting for network” with inspectable history, while IP violations and direct-route refusals remain visible. Recovery rechecks guard exits without lifting the kill switch or changing routing rules.
  The guard page shows service exits before protection options. Checks expose progress and status-read failures, and manual watch-mode checks follow the current rule-selected nodes. Turning the kill switch off also removes its system rules and confirms they are gone. Exit selection counts distinct addresses when nodes share an exit, and the result popover sizes to its content. Rule-selected node notices wrap the full name and clear when the checklist changes; late lookups cannot overwrite a newer selection.
- **Menu bar**: status, start and stop, group selection, and the system proxy toggle.
  A small helper, SluiceMenuBar inside Sluice.app, shows the icon so its menu opens over full-screen apps, and quits with Sluice. The app removes its own status item while the helper is connected, creating a fallback only when the helper is unavailable; reconnect checks require an authenticated reply and resend the current label. Both endpoints verify every Mach request and reply using its audit token: the executable must be inside the same app bundle, with the same signing team for team-signed builds. Appearance notifications retain the image cache, so assigning a status image cannot start a redraw loop.
- **Enhanced mode**: the app starts the core through the approved helper and follows its
  log in `~/Library/Logs/Sluice`. The core runs as the profile's owner; only the utun, routes,
  DNS, forwarding and reading other users' sockets go through a small root `netops` process,
  which checks every command against a whitelist and restores routes and DNS if the core dies. The optional Network Extension build embeds the Rust core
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

Background script events and script-triggered group checks retire with their configuration; existing request hooks remain tied to their requests. Closing a UDP association also cancels a pending XUDP/AnyTLS first connection. Disabling account or token recording suppresses cancelled refresh results, and cancelling an app command stops its child process. Guard reports wait for network readiness and recheck sharing consent before sending.

## Enhanced mode (macOS)

Runtime self-checks expose confirmed route and guard evidence through authenticated `/v1/status.self_checks` and diagnostics. The helper continuously verifies pf enforcement, including interface skip flags. A skipped interface other than `lo0` is reported as a conflict, without changing another program's skip settings; a saved preference alone is not reported as active protection.

运行时网络变化以内核的网络代次为准；系统扩展通过内核接口读取物理 DNS 与恢复决定。应用仅在启动前、旧内核或控制接口不可用时使用系统状态后备。

Set `enhanced-mode = true` and run with `sudo`. Sluice creates a utun device and routes
`0.0.0.0/1` and `128.0.0.0/1` into it. It also points every network service's DNS at a fake-IP
server (`198.18.0.2`), so domain rules still work for apps that ignore proxy settings.
One table (`fakeip.rs`) maps those addresses back to names for every entry point alike, the
HTTP/SOCKS5 listeners included, so an app that resolves through the system DNS and then
CONNECTs to the fake address through the system proxy is routed by name too; the table is
kept across core restarts, and an address it no longer has is routed by the name in the
client's hello or refused, never sent to a node.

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

If the physical network has an IPv6 router and an address beyond link-local, IPv6 is captured as well (`::/1` and `8000::/1`). Fake-IP DNS still answers AAAA queries empty, so domain names use IPv4, while apps that connect to IPv6 addresses directly go through Sluice instead of around it.

Native protocol configuration, chain capabilities, Network Extension behavior and validation limits are documented in the
[user guide](docs/user-guide.md). Build and signing instructions are in the
[release guide](docs/release.md#network-extension-构建与签名). See the
[compatibility limits](docs/user-guide.md#10-兼容范围与未实现功能) for remaining gaps.

## IPv6 and ordered proxy chains

`[General] ipv6 = true|false` (default true) controls whether Sluice itself uses IPv6:
disabled suppresses Sluice's AAAA answers and local IPv6 outbound sockets. In enhanced mode
IPv6 follows the real network both ways, in place: when the network has usable IPv6 (an IPv6
router and an address beyond link-local) direct IPv6 connections are captured through the TUN;
when it has none (including a router that advertises a route but no prefix), or the profile
turns IPv6 off, `block-ipv6-bypass` holds IPv6 back with blackhole routes on the tunnel, so
apps get "no route to host" at once and fall back to IPv4. Route replacement first installs
four temporary `/2` blackhole routes; failures retain that protection and retry rather than
opening a direct IPv6 path. Network Extension settings commit only after a successful system
callback and retry periodically; IPv6 bypass protection also enables `includeAllNetworks`.
See the
[user guide](docs/user-guide.md#出口守护). Remote proxy servers may resolve domain targets themselves.

Create reusable **链路节点 / chain nodes** on the Nodes page (Add › New chain). Drag
concrete nodes from any subscriptions into entry → intermediate → exit order. Chains live
in the node library (`nodes.library`) and are shared by every profile. Saving does not
change the default route or routing mode. Select the chain node as one member of a manual,
URL-test, fallback or load-balance strategy group. The strategy editor has no chain type.
A profile may also write its own `relay` group when a hop should be chosen by a group;
that chain belongs to that profile only. The wire format is the relay representation
(the node library's `[Proxy Group]` holds only relays); a profile-local chain looks like:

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

The loopback soak benchmark samples Linux resources from `/proc` and macOS resources
from `ps` and `/dev/fd`. Invalid readings stop the run instead of becoming zero.
Guarded UDP keeps its own sampled exit evidence and checks a revocable permit after
asynchronous preparation, at the transport queue handoff. Client closure cancels pending
preparation. STUN samples describe their probe path, not every business destination;
UDP remains blocked by default.
Shadowsocks, Shadowsocks 2022 and ShadowsocksR cancel a pending UDP queue send
when the client closes its association, releasing the old transport.
SOCKS UDP reclaims transports after their targets expire and both directions become
idle, preserves active downstream traffic and shared transports still in use, and
limits each control connection to 4,096 transports.

The independent protocol matrix includes pinned Hysteria v1, juicity and sing-box
sing-mux references, records UDP payload sizes, and preserves failed or missing cases.
UDP origin evidence distinguishes receipt from a complete echo send; origin worker
and evidence-writing failures fail the case explicitly as fixture errors.
`sluice::snell=debug` records anonymous TCP connection IDs, frame failure stages and
numeric rejection codes without logging keys or payloads.
Run `cargo test --test soak_sampling` to check the sampler; long-run execution and
monitoring follow [the Linux handoff](docs/muse-linux-testing.md).

## Documentation

Start at the [documentation overview](docs/README.md) (Chinese): the map of every document,
reading order by role and maintenance rules. How the project is developed is fixed
in the [engineering handbook](docs/engineering.md) (the workflow every change follows, status and verification
words, change levels, troubleshooting, design notes, testing, release gate, post-mortems); who owns which fact and where the architecture is heading
is in the [architecture](docs/architecture.md).

- [User guide](docs/user-guide.md): configuration, protocols, usage and compatibility limits.
- [Privileged helper](docs/helper.md): installation, security and troubleshooting.
- [Release guide](docs/release.md): builds, signing, notarization and publishing.
- [Server deployment](deploy/README.md#production-data-disk) covers storage for installers, build caches and release archives, along with [TCP tuning for installer downloads](deploy/README.md#installer-download-throughput).
- [Test matrix](docs/test-matrix.md): test coverage and validation boundaries.
- [Design language](docs/design-language.md): interface conventions.
- [Progress](docs/development.md) (Chinese): current status and the one prioritised backlog; [design notes](docs/design-notes.md), [code map](docs/codemap.md), [development log](docs/dev-log.md) and [post-mortems](docs/postmortems.md) sit beside it.

Update these existing documents as behavior changes, following the rules in the
[documentation overview](docs/README.md#3-文档维护). Avoid dated per-change reports.
