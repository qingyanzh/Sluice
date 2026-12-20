# Sluice server

The account service and the edge gateway for the Sluice website. It is a standalone Rust
project, not part of the core's build. The API contract is in
[`../website/AUTH.md`](../website/AUTH.md).

```
browser ──HTTPS──▶ sluice-gateway ──┬── website/ and dist/ (static)
                   (public)          └── /api/* ──HTTP──▶ sluice-account ──▶ SQLite
                                                         (127.0.0.1 only)    SMTP
```

| Binary | Role |
|---|---|
| `sluice-account` | Email + key accounts: codes, keys, sessions, devices, notices, licenses and orders, app crash/diagnostics reports, the shared egress guard presets, and the admin analytics. Listens on localhost. |
| `sluice-gateway` | The only public listener: serves the site and DMGs, forwards `/api/*`, limits per IP, caps bodies at 16 KB (8 MB for `POST /api/v1/reports`) with a 30-second total body reception deadline, adds request IDs and security headers (CSP, HSTS, `nosniff`, frame denial). Optional HTTPS. |

<!-- toc -->
- [Run locally](#run-locally)
- [Configuration](#configuration)
- [Correctness and lifecycle](#correctness-and-lifecycle)
- [Production checklist](#production-checklist)
- [Tests](#tests)
<!-- /toc -->

## Run locally

```bash
cd server
cargo build --release
COOKIE_SECURE=0 ./target/release/sluice-account &
./target/release/sluice-gateway
```

Open <http://localhost:8080>. Without `SMTP_URL`, mail (including codes) is written to the
account service's log. The website notices the gateway and stops using demo mode.

## Configuration

`sluice-account`

| Variable | Default | |
|---|---|---|
| `ACCOUNT_LISTEN` | `127.0.0.1:8081` | Keep it on localhost; only the gateway should reach it. |
| `DATABASE_PATH` | `sluice-accounts.db` | SQLite file. Back it up. |
| `SERVER_SECRET` | none; random per start only when `COOKIE_SECURE=0` | At least 32 characters. Keys the MACs of codes and tokens; changing it ends every session. The service refuses to start without it unless it runs for plain-HTTP development. |
| `SMTP_URL` | empty (log only) | `smtps://user:pass@smtp.example.com:465`, or `smtp://…:587` for STARTTLS. |
| `MAIL_FROM` | `Sluice <no-reply@sluice.top>` | |
| `LICENSE_SIGNING_KEY` | none; random per start only when `COOKIE_SECURE=0` | Stable base64 32-byte Ed25519 seed. Changing it invalidates license tokens already verified by shipped app keys. The service refuses to start without it unless it runs for plain-HTTP development. |
| `ADMIN_EMAILS` | empty | Comma-separated administrator emails; keep the service and deployment configuration aligned. |
| `TRIAL_DAYS` | `14` | Trial duration; account-device trial markers prevent reuse. |
| `COOKIE_SECURE` | `1` | `0` only for plain-HTTP development, which also lets the two keys above fall back to random stand-ins. |
| `GUARD_SEED` | `/srv/website/…` (Compose), `/srv/sluice/website/…` (systemd), then `../website/guard/presets.json` | The egress guard preset seed merged at every start: new entries are added, entries it retires are retired, an admin's decisions are kept. While the list is empty, `GET /v1/guard/presets` answers 503 so installations keep their copy. |

`sluice-gateway`

| Variable | Default | |
|---|---|---|
| `GATEWAY_LISTEN` | `0.0.0.0:8080` | |
| `SITE_DIR` / `DOWNLOADS_DIR` | `../website` / `../dist` | Served at `/` and `/downloads/`. |
| `ACCOUNT_UPSTREAM` | `http://127.0.0.1:8081` | |
| `TLS_CERT` / `TLS_KEY` | empty | PEM files; when set, the gateway serves HTTPS and sends HSTS. |
| `HTTPS` | `0` | Set `1` when a proxy in front terminates TLS, so HSTS is still sent. |
| `TRUST_FORWARDED` | `0` | `1` only behind a proxy you control: rate limits then use `X-Forwarded-For`. |
| `AUTH_PER_MINUTE` / `API_PER_MINUTE` | `20` / `120` | Per client IP. |

An admin confirming an existing guard entry takes ownership of that decision even if its status is unchanged, so seed updates cannot undo it. Automatic app reports must match complete vendor bundle components.

The existing account-service sweeper also enforces analytics retention at startup and about every ten minutes, without waiting for another visit or guard report. Visitor keys and digests expire after their UTC day; aggregate site counts remain for 400 days, and guard report/usage details for 30 days. Downtime delays cleanup until the service restarts; published presets and admin decisions are retained.

Report downloads use an ASCII fallback plus an encoded UTF-8 filename, including for names containing controls. Import-compatibility summaries ignore nonpositive counters and saturate totals. Admin endpoints share one authorization check.

Order CSV exports share the console list's status, search, plan, Beijing date range and sorting rules, with the existing 100,000-record cap. Lifetime-only license edits allow a zero-seat, zero-expiry term; positive term seats still require an expiry.

A full rate-limit identity table is pruned at most once per second. New-identity floods retain live quotas and cannot trigger a full-table scan on every rejected request.

Key hashing and verification run in a shared pool of two blocking workers with at most sixteen queued requests. A full queue returns 429 with a retry hint. Cancelling an HTTP request keeps the worker reservation until its Argon2 computation finishes. The timing-equalization hash is initialized there too.

Verified sign-ins commit the current key check, device seat, trial-use marker and session together. A concurrent key rotation or disable prevents the old verification from creating a session, and parallel device logins cannot overbook seats. Trial creation never overwrites an existing license.

Upgrade orders retain the entitlement ledger revision used to quote their price. If that revision changes before payment, settlement returns 409 and leaves the order unpaid; create a new order. Pending upgrades from older schemas also need a new quote. Additive orders continue to stack.

Key replacement rechecks the authenticated key snapshot, enabled account and (for rotation) live caller in its transaction. Recovery or revocation during hashing prevents the old session from replacing the key. A device rotating its key keeps its registered seat; other sessions and devices are removed.

Account IDs come from a transactional, persistent high-water mark. Migration seeds it from accounts and historical trial-device markers, so deleting and recreating even the last account cannot restart a Mac’s trial.

Reported guard hosts remain pending for admin approval regardless of device count. The console’s “守护主机审核” page approves or rejects them through the existing guard admin API; three installation IDs are only a review signal. Previously published hosts are preserved.

## Correctness and lifecycle

The guarantees above describe server implementation, not a fresh production verification. Full request/response fields belong to [AUTH.md](../website/AUTH.md); production migration, backup and restart steps belong to the [upgrade guide](../deploy/UPGRADE-GUIDE.zh.md).

## Production checklist

- Set `SERVER_SECRET` from a secret store, and `SMTP_URL` / `MAIL_FROM` for a domain with
  SPF, DKIM and DMARC.
- Serve HTTPS: give the gateway a certificate, or put Caddy/nginx in front with
  `HTTPS=1 TRUST_FORWARDED=1`.
- Run both as services (systemd or launchd) with restart on failure; keep the database on
  a backed-up volume.
- Rate limits live in memory, so run one account service instance. Several instances need
  a shared limiter and a shared database. Identity buckets are bounded; when full, new
  identities are rejected until old buckets expire without resetting existing daily quotas.
- Entitlements are an append-only ledger (`entitlements`); `licenses` is its transactional
  projection. Purchases replay their original plan, mode and payment time; refunds omit that
  purchase, in any order. Absolute admin edits remain authoritative at their position in the
  ledger; batch extensions remain relative operations. Refunding a purchase before a later
  absolute admin edit therefore preserves that edit.
- Startup migrates provable legacy snapshot chains without changing current rights. Ambiguous
  chains or missing history preserve the current license as a baseline and mark their orders
  `manual_review`; the console displays this and disables automatic refund. The API returns
  `refund_conflict` (409) for these records. Review their historic entitlements manually.
- Payment/refund status, ledger entries and projected license commit in one SQLite transaction;
  a storage failure rolls all of them back. Admin edits and extensions re-read the license in
  their write transaction. Admin date filters accept real calendar dates in years 1–9999.

## Tests

```bash
cargo test
```

Unit tests cover key format and normalisation, code and token shapes, rate limiting and
date formatting. `tests/flows.rs` drives the API end to end with an in-memory database and
mailer: sign-up, sign-in, rotation, recovery, sign-out, devices and their notices,
single-use and expiring codes, attempt and request limits, identical answers for unknown
addresses, and both languages; and the gateway against a live account service: static
files, headers, proxying with cookies, body and method limits, per-IP limits and a dead
upstream.
