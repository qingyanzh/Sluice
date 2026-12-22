# Deploying the Sluice website and account service

First installation of the website and account service. Upgrades of the running site follow
[UPGRADE-GUIDE.zh.md](UPGRADE-GUIDE.zh.md). Deploy only when the user asks for it.

Two ways to run the same pieces: Docker Compose or systemd on a Linux host.
Both put Caddy in front for HTTPS; Caddy obtains and renews certificates by itself.

```
internet ─▶ Caddy :443 ─▶ sluice-gateway :8080 ─┬─ website/, downloads/
                                                 └─ /api ─▶ sluice-account :8081 ─▶ SQLite, SMTP
```

<!-- toc -->
- [Before you start](#before-you-start)
- [Docker Compose](#docker-compose)
- [systemd (bare host)](#systemd-bare-host)
- [After deploying](#after-deploying)
- [Notes](#notes)
<!-- /toc -->

## Before you start

- A Linux host with ports 80 and 443 open.
- A domain whose A/AAAA records point at the host (and `www` if you want the redirect).
- An SMTP account that may send from your domain. Set SPF, DKIM and DMARC for it, or
  codes will land in spam.
- A long random secret: `openssl rand -base64 48`.
- Fill in the operator, contact addresses and dates in `website/terms.html` and
  `website/privacy.html`, and have them reviewed.

## Docker Compose

```bash
cp deploy/.env.example deploy/.env      # fill in SITE_DOMAIN, ACME_EMAIL, SERVER_SECRET, LICENSE_SIGNING_KEY, SMTP_URL
PUBLISH_TEMPLATES=1 scripts/site-release.sh  # first deployment: two native DMGs and templates
docker compose -f deploy/compose.yaml up -d --build
```

The account service keeps its database in the `accounts` volume; only Caddy publishes
ports. Logs: `docker compose -f deploy/compose.yaml logs -f`.

Backups:

```bash
docker compose -f deploy/compose.yaml exec account sluice-account backup /data/backup-$(date +%F).db
docker compose -f deploy/compose.yaml cp account:/data/backup-$(date +%F).db ./
```

For upgrades, rebuild and recreate only the services that changed.

## systemd (bare host)

```bash
# Build on a machine with Rust, then copy the two binaries to the host.
python3 deploy/build-server.py
sudo install -m 0755 server/target/release/sluice-account server/target/release/sluice-gateway /usr/local/bin/

sudo useradd --system --home-dir /var/lib/sluice --shell /usr/sbin/nologin sluice
sudo install -d -m 0755 /srv/sluice /etc/sluice
sudo cp -R website /srv/sluice/website
PUBLISH_TEMPLATES=1 scripts/site-release.sh /tmp/sluice-downloads && sudo cp -R /tmp/sluice-downloads /srv/sluice/downloads
sudo install -m 0600 deploy/.env.example /etc/sluice/sluice.env   # then edit it

sudo cp deploy/systemd/*.service deploy/systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now sluice-account sluice-gateway sluice-backup.timer
```

Install Caddy from its package repository, copy `deploy/Caddyfile` to
`/etc/caddy/Caddyfile`, and set `SITE_DOMAIN` and `ACME_EMAIL` in Caddy's environment
(for example with `systemctl edit caddy` and `Environment=`). `UPSTREAM` defaults to
`127.0.0.1:8080`.

The backup timer keeps 14 daily copies in `/var/lib/sluice/backups`; copy them off the
host too. Restore by stopping `sluice-account`, replacing `/var/lib/sluice/accounts.db`
with a backup, and starting it again.

### Updates

Follow [`UPGRADE-GUIDE.zh.md`](UPGRADE-GUIDE.zh.md): compare against the last released
commit and do only the steps the change needs.

### Installer download throughput

Compare a public HTTPS download with the same request on the origin using
`curl --resolve sluice.top:443:127.0.0.1`. Use `ss -ti` on the origin during
the public download to check the TCP congestion algorithm and retransmissions.

BBR helps on lossy long routes. Load `tcp_bbr` in `/etc/modules-load.d/sluice-downloads.conf`
and set `net.ipv4.tcp_congestion_control = bbr` in `/etc/sysctl.d/60-sluice-downloads.conf`;
apply both at once with `sudo modprobe tcp_bbr` and
`sudo sysctl -w net.ipv4.tcp_congestion_control=bbr`. To roll back, remove the two files and
set the value back to `cubic`.

## After deploying

```bash
curl -fsS https://YOUR_DOMAIN/healthz            # ok
curl -fsS https://YOUR_DOMAIN/api/v1/health      # {"ok":true}
curl -sI  https://YOUR_DOMAIN/ | grep -i strict-transport-security
```

Then sign up with a real address, check that the code arrives, sign in, and open My
account. The shipping pages always call `/api`; no demo banner should appear.

## Notes

- Run one account service: rate limits are kept in memory.
- Changing `SERVER_SECRET` ends every session and invalidates pending codes; account keys
  keep working.
- The gateway trusts `X-Forwarded-For` only with `TRUST_FORWARDED=1`, and then only its
  last entry. Caddy here replaces the header with the real client address.
