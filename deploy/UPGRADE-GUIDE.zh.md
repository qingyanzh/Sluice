# Sluice 服务器部署指南

> 写给执行部署的人或 AI 助手。先按第 1 节判断这次要做哪几项，**只做对应的步骤**；每步核对输出，与预期不符就停下来报告，不要猜测或跳过。新服务器的首次安装见 [`README.md`](README.md)。

<!-- toc -->
- [0. 生产环境](#0-生产环境)
- [1. 判断这次要做什么](#1-判断这次要做什么)
- [2. 部署前检查](#2-部署前检查)
- [3. 发布新版应用](#3-发布新版应用)
- [4. 只更新智能配置模板](#4-只更新智能配置模板)
- [5. 服务端有变化时](#5-服务端有变化时)
- [6. 回滚](#6-回滚)
- [7. 安全规则](#7-安全规则)
- [8. 交付](#8-交付)
<!-- /toc -->

## 0. 生产环境

线上 `https://sluice.top` 是一台 Ubuntu 24.04 主机，用 systemd 运行（不是 Docker）。2026-12-17 起是 Oracle Cloud 的 ARM（aarch64）机器，服务端二进制在这台机器上原生构建。登录用户是 `ubuntu`，用 `sudo` 执行；下文的 `root@SERVER` 命令改用 `ubuntu@SERVER` 并在远端命令前加 `sudo`，构建要用 `sudo -i`（Rust 工具链装在 root 的 `~/.cargo`）。同一台机器上还运行着与 Sluice 无关的 `sing-box`（TCP/UDP 8443）和 `clash-sub`（TCP 8880），部署时不要动它们，也不要占用这两个端口。

```
互联网 ─▶ Caddy :443 ─▶ sluice-gateway :8080 ─┬─ /srv/sluice/website、/srv/sluice/downloads
                                               └─ /api ─▶ sluice-account :8081 ─▶ /var/lib/sluice/accounts.db
```

| 路径 | 用途 |
| --- | --- |
| `/srv/sluice/website` | 官网；`extensions/` 是独立发布的扩展，同步网站时排除 |
| `/srv/sluice/downloads` | 安装包、更新源、`SHA256SUMS`、`templates/` |
| `/opt/sluice-releases/<提交>` | 服务端源码快照，只在服务端变化时上传 |
| `/opt/sluice-build` | 服务端编译缓存，跨版本保留 |
| `/root/sluice-upgrade-backups/` | 每次部署的回滚备份 |
| `/var/lib/sluice/backups/` | 数据库每日备份（`sluice-backup.timer`，保留 14 份） |

网关每次请求都从磁盘读网站和下载目录，**同步文件即生效，不需要重启**。账户服务只在启动时合并 `website/guard/presets.json`。

## 1. 判断这次要做什么

先找上次发布的提交（`docs/release.md`“发布历史”表第一行的“发布提交”，下称 `$PREV`），再看改了什么：

```bash
git diff --stat $PREV HEAD -- server/ website/ scripts/templates.py
```

| 改动 | 要做的 | 不做的 |
| --- | --- | --- |
| 新版应用（两份 DMG 与更新源） | 第 2、3 节 | — |
| 只有 `website/` | 第 2 节，第 3 节只做 3.4、3.6 | 不传安装包和更新源 |
| `website/guard/presets.json` | 同步网站后 `systemctl restart sluice-account` | 不重新构建 |
| 智能配置模板 | 第 4 节 | 不重发应用 |
| `server/src`、`server/Cargo.toml`、`server/Cargo.lock` | 第 5 节 | — |

`server/` 没有变化时，**不上传源码、不在服务器上构建、不备份数据库、不重启服务**。

以下步骤已经不再每次执行，不要加回来：

- **定期清理服务器**：只在第 2 节发现空间不足时才清理。
- **整站与数据库的全量备份**：网站可从 Git 的 `$PREV` 恢复；数据库有每日备份，只有服务端变化时才另做一份。每次只备份会被覆盖、无法从 Git 重建的更新源与校验和。
- **在服务器上用 OpenSSL 重新验签**：`site-release.sh` 签名时已核对签名长度与文件大小，上传后用 `sha256sum -c` 证明服务器上的字节与本机一致即可。
- **从网关以外完整下载一次安装包**：只在用户反映下载慢时做，方法见 [`README.md`](README.md#installer-download-throughput)。
- **核对服务进程的 PID 与启动时间、守护清单 ETag/304、未授权 401 等接口检查**：只在服务端变化或重启账户服务后做（第 5.5 节）。

## 2. 部署前检查

一条命令看完空间、挂载、构建任务和服务状态：

```bash
ssh ubuntu@SERVER 'df -h /; pgrep -xl "cargo|rustc" || echo no-build; systemctl is-active sluice-account sluice-gateway caddy'
```

预期：`no-build`，三个服务 `active`。这台机器没有单独的数据盘，所有目录都在系统盘上。

系统盘可用空间少于 2 GB 时才清理：只删除已确认无用的失败构建残留和传输临时文件。保留编译缓存（有构建在跑时绝不清理）、当前及回滚版本、数据库与备份、历史安装包和 `website/extensions/`；不按日期批量删除下载或备份。

## 3. 发布新版应用

前提：已按 `docs/release.md` 第 0.3、0.4 节打包并运行 `site-release.sh`，`deploy/downloads/` 里有本版两份 DMG、`SHA256SUMS` 和两份签名的更新源。下文 `V=本版版本号`。

顺序是：安装包 → 核对 → 网站 → 更新源。更新源最后上传，在线客户端收到通知时安装包一定已经就位。

3.1 上传两份安装包（用确切文件名，不用 `Sluice-*.dmg`，以免带入旧通用包；DMG 已压缩，不加 `-z`）：

```bash
rsync -a --partial deploy/downloads/Sluice-$V-apple-silicon.dmg deploy/downloads/Sluice-$V-intel.dmg root@SERVER:/srv/sluice/downloads/
```

3.2 在服务器上用本机的校验和核对，两行都应为 `OK`：

```bash
ssh root@SERVER 'cd /srv/sluice/downloads && sha256sum -c -' < deploy/downloads/SHA256SUMS
```

3.3 备份将被覆盖的更新源与校验和：

```bash
ssh root@SERVER "B=/root/sluice-upgrade-backups/release-$V && mkdir -p \$B && cp -a /srv/sluice/downloads/appcast*.xml /srv/sluice/downloads/SHA256SUMS \$B/ && ls \$B"
```

3.4 同步网站（排除独立发布的扩展）：

```bash
rsync -a --checksum --delete --exclude=/extensions/ website/ root@SERVER:/srv/sluice/website/
```

3.5 最后上传校验和与更新源（`appcast-arm64.xml` 放最后：网关的新版本提醒读它）：

```bash
scp deploy/downloads/SHA256SUMS deploy/downloads/appcast.xml deploy/downloads/appcast-x86_64.xml deploy/downloads/appcast-arm64.xml root@SERVER:/srv/sluice/downloads/
```

3.6 验证：

```bash
curl -fsS https://sluice.top/api/v1/health                                        # {"ok":true}
curl -fsS https://sluice.top/downloads/appcast-arm64.xml | grep -o '<sparkle:version>[0-9]*'   # 本版构建号
curl -fsS https://sluice.top/downloads/appcast-x86_64.xml | grep -o '<sparkle:version>[0-9]*'  # 同一构建号
curl -sS -D - -o /dev/null https://sluice.top/api/v1/health | grep -i x-sluice-latest-build      # 同一构建号
for a in apple-silicon intel; do
  curl -fsSI https://sluice.top/downloads/Sluice-$V-$a.dmg | grep -iE '^(HTTP|content-length)'
  stat -f %z deploy/downloads/Sluice-$V-$a.dmg                                  # 与上面的 Content-Length 相同
done
curl -fsS https://sluice.top/download.html | grep -c "$V"                         # 大于 0
```

网关不接受 API 的 HEAD 请求，所以第四条用 `-D -` 读响应头。

## 4. 只更新智能配置模板

先按 `docs/release.md`“只更新智能配置模板”生成并签名到 `deploy/downloads/templates/`，然后：

```bash
ssh root@SERVER 'cp -a /srv/sluice/downloads/templates /root/sluice-upgrade-backups/templates-$(date -u +%Y%m%dT%H%M%SZ)'
rsync -a --checksum deploy/downloads/templates/geosite.dat deploy/downloads/templates/geosite.dat.sig root@SERVER:/srv/sluice/downloads/templates/   # GeoSite 未重新生成时省略
rsync -a --checksum deploy/downloads/templates/smart-*.yaml deploy/downloads/templates/smart-*.yaml.sig root@SERVER:/srv/sluice/downloads/templates/
(cd deploy/downloads/templates && shasum -a 256 *) | ssh root@SERVER 'cd /srv/sluice/downloads/templates && sha256sum -c -'
curl -fsS https://sluice.top/downloads/templates/smart-cn.yaml | sed -n 2,4p     # 新的模板版本号
```

先传 GeoSite 再传模板：客户端拿到模板时，它核对过的数据库已经在线。客户端不接受版本号更低的模板，撤回内容要发布一个版本号更高、内容为旧模板的版本。

## 5. 服务端有变化时

5.1 上传源码快照并构建。`build-server.py` 按源码、依赖、工具链和产物摘要判断，未变化时直接复用，否则测试、Clippy、release 构建各跑一次：

```bash
C=$(git rev-parse HEAD)
git archive HEAD server deploy/build-server.py | ssh root@SERVER "mkdir -p /opt/sluice-releases/$C && tar -x -C /opt/sluice-releases/$C"
ssh root@SERVER "cd /opt/sluice-releases/$C && python3 deploy/build-server.py --target-dir /opt/sluice-build/target"
```

`--target-dir` 每次用同一个目录，否则会从头编译。

5.2 备份当前二进制和数据库（数据库备份放在服务账户能写的 `/var/lib/sluice/backups/`，名字不以 `accounts-` 开头，不会被每日备份轮换删掉）：

```bash
ssh root@SERVER "B=/root/sluice-upgrade-backups/server-$C && mkdir -p \$B && cp -a /usr/local/bin/sluice-account /usr/local/bin/sluice-gateway \$B/ && sudo -u sluice env DATABASE_PATH=/var/lib/sluice/accounts.db /usr/local/bin/sluice-account backup /var/lib/sluice/backups/pre-$C.db && ls -l \$B /var/lib/sluice/backups/pre-$C.db"
```

5.3 `server/src/store.rs` 的 `MIGRATIONS` 有新增时，先在副本上试迁移（`backup` 子命令打开数据库时会执行迁移），成功才继续：

```bash
ssh root@SERVER "cp /var/lib/sluice/backups/pre-$C.db /tmp/migrate-test.db && DATABASE_PATH=/tmp/migrate-test.db /opt/sluice-build/target/release/sluice-account backup /tmp/migrate-test-out.db && echo migrate-ok; rm -f /tmp/migrate-test*.db"
```

5.4 只安装并重启有变化的二进制（`website/` 有变化时先做 3.4，账户服务启动时才读到最新的守护清单）：

```bash
ssh root@SERVER 'for b in sluice-account sluice-gateway; do
  cmp -s /opt/sluice-build/target/release/$b /usr/local/bin/$b && continue
  install -m 0755 /opt/sluice-build/target/release/$b /usr/local/bin/$b && systemctl restart $b && echo "restarted $b"
done; systemctl is-active sluice-account sluice-gateway; journalctl -u sluice-account -n 30 --no-pager'
```

日志里不应有迁移错误或 `no guard preset seed found`。

5.5 验证（重启了账户服务时也做）：

```bash
curl -fsS https://sluice.top/api/v1/health                                        # {"ok":true}
curl -fsS https://sluice.top/api/v1/license/public-key                            # key 与部署前相同
curl -s -o /dev/null -w '%{http_code}\n' https://sluice.top/api/v1/guard/presets  # 200
curl -s -o /dev/null -w '%{http_code}\n' https://sluice.top/api/v1/admin/orders   # 401
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://sluice.top/api/v1/orders -H 'content-type: application/json' -d '{"seats":1}'   # 401
```

`public-key` 的 key 变了说明授权签名私钥没有正确载入，立即回滚。

## 6. 回滚

- **应用**：把 `/root/sluice-upgrade-backups/release-<版本>/` 里的更新源与 `SHA256SUMS` 复制回 `/srv/sluice/downloads/`。安装包不删。
- **网站**：从 `$PREV` 导出 `website/` 到独立临时目录，再按 3.4 的排除规则同步；不在有未提交改动的本地工作区用 `git checkout` 覆盖当前网站。
- **服务端**：把 `server-<提交>/` 里的二进制装回 `/usr/local/bin/` 并重启。回滚前核对本次迁移与旧二进制的兼容性，不能只凭“增加表和字段”判断。需要恢复数据库时先停止 `sluice-account`，保留当前数据库及 WAL/SHM 供排查，按已验证的 SQLite 备份恢复程序处理后再启动；不要让旧 sidecar 与恢复副本混用。

## 7. 安全规则

1. 不要把 `SERVER_SECRET`、`LICENSE_SIGNING_KEY`、SMTP 密码、Turnstile 密钥打印到聊天、日志或提交到 Git；它们只在 `/etc/sluice/sluice.env`（权限 `600`）。
2. 不要改动或重新生成 `SERVER_SECRET`（所有人会退出登录）和 `LICENSE_SIGNING_KEY`（已发布的应用全部无法验证授权）。
3. 只运行一个账户服务实例：限流数据在内存中。
4. 下单返回 `503 payments_disabled` 时，检查服务器 `/etc/caddy/Caddyfile` 里是否有独立于仓库的 `@payments_disabled` 拦截（2026-11-05 已移除）；修改前备份，`caddy validate --config /etc/caddy/Caddyfile` 通过后 `systemctl reload caddy`。

## 8. 交付

在 `docs/release.md`“发布历史”表加一行（发布提交、构建号、回滚备份目录、Apple 芯片包 SHA-256），更新 `docs/development.md` 当前状态：做了第 1 节里的哪几项、各项验证结果，以及没有做的验证。
