# Deploying the Sluice website and account service

This document describes first installation and host layout. Existing production upgrades use [UPGRADE-GUIDE.zh.md](UPGRADE-GUIDE.zh.md), selecting only the steps required by the changed components. All deployment and packaging commands require the user's instruction.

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

For upgrades, compare the deployed revision and changed services first. Regenerate feeds only for an app release, and rebuild/recreate only changed service images. Do not turn the first-install command into an unconditional rebuild of every service. Production systemd upgrades follow the dedicated upgrade guide.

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

Production updates follow [`UPGRADE-GUIDE.zh.md`](UPGRADE-GUIDE.zh.md). Compare
against the last released commit and do only what changed:

- **App release**: upload the two native DMGs by explicit name (a `Sluice-*.dmg`
  glob can pick up an old universal package), check them with `sha256sum -c`,
  back up the feeds, sync the website, then upload `SHA256SUMS` and the feeds last.
- **Website only**: sync `website/` (keeping `website/extensions/`). The gateway
  reads files from disk, so no restart is needed. Restart `sluice-account` only
  when `website/guard/presets.json` changed; it merges that file at start.
- **Templates**: upload `downloads/templates/`, GeoSite before templates.
- **Server sources**: build with `deploy/build-server.py` on the host, back up the
  binaries and database, test new migrations on a copy, and install and restart
  only the binaries that differ.

When `server/` is unchanged there is no source upload, build, database backup or
restart.

### Pre-deployment check

Before a deployment, check free space, the downloads mount, running builds and
both services in one command (see the guide). Clean up only when the data disk
has less than 2 GB free, and then only confirmed failed-build outputs and
transfer leftovers. Never clean a cache a running build uses. Keep the current
and rollback releases, databases and backups, published installers, feeds and
`website/extensions/`; do not prune downloads or backups by age.

### Production data disk

Since 2026-12-17 `sluice.top` runs on a single-disk ARM host and has no separate data disk;
the layout below describes the previous host and applies when a data disk is added.

The previous systemd deployment at `sluice.top` mounted its ext4 data disk at `/data` by UUID
in `/etc/fstab`. Bind mounts keep the paths used by the gateway, upload commands,
builds and rollback procedures.

| Deployment path | Directory on the data disk |
| --- | --- |
| `/srv/sluice/downloads` | `/data/sluice/downloads` |
| `/opt/sluice-build` | `/data/sluice/ops/build` |
| `/opt/sluice-releases` | `/data/sluice/ops/releases` |
| `/root/sluice-upgrade-backups` | `/data/sluice/ops/upgrade-backups` |

Keep the website in `/srv/sluice/website`, and the live account database and its
timer-managed backups in `/var/lib/sluice`. The release rollback snapshots under
`/root/sluice-upgrade-backups` are separate from the account backup timer. Keep
`/data/sluice/ops` owned by root with mode `0700`.

To reproduce this layout, mount the data disk at `/data` first and create the
directories on both sides of the table. When migrating an existing host, pause
release uploads, builds and rollback backup jobs. Copy each directory's contents
with `rsync -aHAXSx --numeric-ids` and compare the copies with
`rsync -aHAXSx --numeric-ids --dry-run --checksum --delete --itemize-changes`.
An unchanged copy produces no itemized changes. Keep the originals through
verification.

Add the following bind mounts to `/etc/fstab` after the data disk entry.

```fstab
/data/sluice/downloads             /srv/sluice/downloads        none bind,nofail,x-systemd.requires-mounts-for=/data 0 0
/data/sluice/ops/build             /opt/sluice-build            none bind,nofail,x-systemd.requires-mounts-for=/data 0 0
/data/sluice/ops/releases          /opt/sluice-releases         none bind,nofail,x-systemd.requires-mounts-for=/data 0 0
/data/sluice/ops/upgrade-backups   /root/sluice-upgrade-backups  none bind,nofail,x-systemd.requires-mounts-for=/data 0 0
```

Add `/etc/systemd/system/sluice-gateway.service.d/10-downloads-mount.conf` so the
gateway waits for its downloads mount at startup.

```ini
[Unit]
RequiresMountsFor=/srv/sluice/downloads
```

Run `sudo findmnt --verify`, then `sudo systemctl daemon-reload`. Start each
mount unit with `sudo systemctl start "$(systemd-escape --path --suffix=mount "$path")"`,
where `path` is the corresponding deployment path in the table. Confirm the
mounts with `findmnt`, check `df -h / /data`, and verify the public account
health endpoint and the three appcasts. Use `sha256sum -c SHA256SUMS` from
`/srv/sluice/downloads` to verify the current installers against the release manifest.

During migration, mounting over an existing directory hides the original files.
Confirm the live gateway serves the files on the data disk before removing the
originals. Use a temporary non-recursive bind mount of `/` to access the hidden
system-disk directories, then unmount that temporary view.

To revert the layout, pause writes, check system-disk capacity, and sync the current
data-disk contents back into the underlying system-disk directories through that
temporary view. Restore `fstab`, remove the gateway drop-in, reload systemd,
and unmount the four bind mounts. Recheck the public health endpoint and downloads.

### Installer download throughput

Compare a public HTTPS download with the same request on the origin using
`curl --resolve sluice.top:443:127.0.0.1`. Use `ss -ti` on the origin during
the public download to check the TCP congestion algorithm and retransmissions.

The production gateway uses BBR for new TCP connections. Load `tcp_bbr` via
`/etc/modules-load.d/sluice-downloads.conf` and set
`net.ipv4.tcp_congestion_control = bbr` in
`/etc/sysctl.d/60-sluice-downloads.conf` for the reboot configuration. Apply
the setting to a running host with `sudo modprobe tcp_bbr` and
`sudo sysctl -w net.ipv4.tcp_congestion_control=bbr`. To roll back on this host,
remove the two configuration files and set the congestion control back to
`cubic`. A new connection can resume an existing installer transfer with an
HTTP range request.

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
