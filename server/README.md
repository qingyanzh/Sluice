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
- [Behaviour worth knowing](#behaviour-worth-knowing)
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

## Behaviour worth knowing

**Sign-in and keys**

- Key hashing runs in a pool of two blocking workers with at most sixteen queued requests; a full
  queue answers 429 with a retry hint. A cancelled request keeps its place until its Argon2
  computation ends.
- A verified sign-in commits the key check, device seat, trial marker and session together, so a
  concurrent key rotation or disable cannot leave a session behind and parallel logins cannot
  overbook seats. Replacing a key rechecks the same facts in its transaction.
- Account IDs come from a persistent high-water mark: deleting and recreating an account cannot
  restart a Mac's trial.

**Orders and licenses**

- `entitlements` is an append-only ledger and `licenses` its transactional projection. Refunds
  replay it without the refunded purchase, in any order; an absolute admin edit stays
  authoritative at its place in the ledger.
- An upgrade order keeps the ledger revision its price was quoted from. If that changed before
  payment, settlement answers 409 and the order stays unpaid: create a new one.
- Orders whose history cannot be rebuilt are marked `manual_review`, and automatic refund answers
  `refund_conflict` (409). Review them by hand.

**Guard presets and reports**

- Reported guard hosts wait for an admin whatever their device count. A status an admin confirms
  is theirs: later seed updates do not undo it.
- The sweeper runs at startup and about every ten minutes. Visitor keys expire after their UTC
  day, aggregate site counts after 400 days, guard report details after 30.

**Limits**

- Rate limits live in memory. A full identity table is pruned at most once a second and never
  drops live quotas; new identities are refused until old ones expire.

## Production checklist

- Set `SERVER_SECRET` from a secret store, and `SMTP_URL` / `MAIL_FROM` for a domain with
  SPF, DKIM and DMARC.
- Serve HTTPS: give the gateway a certificate, or put Caddy/nginx in front with
  `HTTPS=1 TRUST_FORWARDED=1`.
- Run both as services (systemd or launchd) with restart on failure; keep the database on
  a backed-up volume.
- Run one account service instance: rate limits are in memory.

## Tests

```bash
cargo test
```

`tests/flows.rs` drives the API end to end with an in-memory database and mailer, and the gateway
against a live account service. Production upgrades, backups and migrations are in the
[upgrade guide](../deploy/UPGRADE-GUIDE.zh.md).
