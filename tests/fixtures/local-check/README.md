# Offline local checks

Use `scripts/local-check.sh --help` to select checks. The default set includes app/DMG packaging and a smoke check that starts a core; run those only when authorized and in the permitted environment. For an ordinary offline configuration check, use `scripts/local-check.sh --only routes,convert` from any directory. It prints a result for each
named check, writes logs and `summary.tsv` to `target/local-check` (override with
`OUT`), and exits nonzero if any check fails. Use `--help` for check names,
`--only routes,convert` for a subset, or repeat `--skip name` to exclude checks.
Missing tools or cached Swift dependencies are SKIP; real command failures
remain FAIL, including sandbox permission failures. The smoke check reports
SKIP explicitly when the sandbox forbids binding loopback sockets.

Cargo uses offline, locked resolution and private copies of its existing cache.
Swift uses the existing Sparkle checkout and binary artifact with automatic
resolution disabled. Install/cache dependencies separately before running.
Every check has a disposable HOME, including Foundation preferences and build
tool caches. The app check builds the host architecture; the dmg check builds and verifies both the Apple Silicon and Intel installers. Both use ad-hoc signing.

`links.txt` covers a subset of supported share-link schemes: SS, VMess,
VLESS (TLS and Reality), Trojan, Hysteria2 (both spellings), and AnyTLS.
The credentials are fake and all endpoints are loopback. The parser also supports
TUIC and SOCKS/HTTP share links; this fixture is not a complete protocol matrix.
WireGuard native/YAML/share-link import and SSR support are defined by the current parser and protocol guide; their absence from `links.txt` is a fixture coverage limit, not lack of product support. See the [protocol guide](../../../docs/user-guide.md#协议与链式能力).
`clash.yaml` and `surge.conf` exercise file subscription imports through CLI
`check` and `route`.

`rules.conf` and `routes.json` assert each rule's name, policy and outbound,
including connection context supplied by the new optional `route` flags
`--process`, `--src`, `--proto`, `--in-port`, and `--url`. A tiny synthetic MMDB
generated in the temporary directory exercises GEOIP and IP-ASN without any
downloaded geodata. It maps IPv4 addresses to reserved country ZZ / ASN 64512.

Example configs are checked from temporary copies, replacing remote rule-list
or subscription sources with these local fixtures; substitutions are logged.
`check` does not activate their enhanced-mode settings, DNS upstreams or health
checks. `GeneratedConfigTests` dumps the app's actual starter config and each
structured group generator's output for CLI validation.

Diagnostics are unzipped and all files scanned for every credential derived
from the config, raw share links, and a fake subscription URL. The URL is in a
config comment so the export's nested `check` never fetches it.

The smoke check uses only DIRECT/REJECT, a select group and FINAL REJECT. It
asserts the selected control API routes, including PUT aliases and harmless mutations.
`/v1/events` is SSE: its status and JSON data frames are checked separately.
Closing a nonexistent connection deliberately expects 404. Node/group probes
explicitly target the loopback API. Finally it tests both proxy inbounds,
sends SIGTERM, requires exit within five seconds, and rebinds all three ports.
These fixtures do not set system proxies or enable TUN. The smoke check still starts and stops a real core, so it is excluded on the everyday development Mac by the project constraint; use an isolated VM or dedicated machine.
