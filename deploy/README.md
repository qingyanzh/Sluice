# Deploying the Sluice website and account service

Two ways to run the same pieces: Docker Compose (recommended) or systemd on a Linux host.
Both put Caddy in front for HTTPS; Caddy obtains and renews certificates by itself.

```
internet ─▶ Caddy :443 ─▶ sluice-gateway :8080 ─┬─ website/, downloads/
                                                 └─ /api ─▶ sluice-account :8081 ─▶ SQLite, SMTP
```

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
cp deploy/.env.example deploy/.env      # fill in SITE_DOMAIN, ACME_EMAIL, SERVER_SECRET, SMTP_URL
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

Upgrade: pull the repository, then `scripts/site-release.sh` (for new DMGs) and
`docker compose -f deploy/compose.yaml up -d --build`.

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

### Faster updates

Publish only Apple Silicon and Intel DMGs using explicit file names. A `Sluice-*.dmg`
glob can accidentally include an old universal package. Keep historical downloads and
rollback copies. Upload and verify packages before replacing the two native appcasts;
`appcast.xml` is an empty legacy compatibility feed. Website release notes and gateway
build announcements read `appcast-arm64.xml`.

App-only and website-only updates do not build or restart services. Template releases
are separate: `site-release.sh` does not download/check/sign GeoSite by default;
`PUBLISH_TEMPLATES=1` opts in. Use incremental rsync, avoid compression for DMGs that
are already compressed, and preserve `website/extensions/`.

On the Linux build host run `python3 deploy/build-server.py`. It reuses binaries only
when source, dependencies, toolchain, Cargo configuration and binary hashes match the
last successful validation. Otherwise it runs tests, Clippy and release build once,
under a shared-cache lock. Failures or source edits during validation cannot produce a
success stamp. `--force` revalidates. Keep the target directory between releases;
`--target-dir /data/sluice/cargo-target` is supported (install from that same path).
Compare built and installed binaries and restart only when they differ, after the
normal database backup and compatibility checks. Sync the website before restarting
so account startup sees the latest guard presets. Docker builds use locked BuildKit
registry and target caches; `/out` binaries persist in the image after the mount ends.

### Pre-deployment cleanup

Before every server deployment, check `df -h / /data`, inspect large build-cache
and temporary directories with `du`, and confirm whether any builds or tests are
running. Remove confirmed obsolete failed-build outputs, old compiler caches and
completed transfer archives. Keep caches used by active jobs; clean them only
after those jobs finish. Preserve the current release and rollback releases,
live databases and backups, published installers, appcasts, and extension files.
Do not prune downloads or backups by age as part of routine cleanup.

Check disk usage again and confirm `sluice-account` and `sluice-gateway` are
active before uploading the new release. Report the space reclaimed with the
release result. Website synchronization must preserve the independently deployed
`website/extensions/` directory.

### Production data disk

The systemd deployment at `sluice.top` mounts its ext4 data disk at `/data` by UUID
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
account. The pages detect the API by themselves; no demo banner should appear.

## Notes

- Run one account service: rate limits are kept in memory.
- Changing `SERVER_SECRET` ends every session and invalidates pending codes; account keys
  keep working.
- The gateway trusts `X-Forwarded-For` only with `TRUST_FORWARDED=1`, and then only its
  last entry. Caddy here replaces the header with the real client address.
