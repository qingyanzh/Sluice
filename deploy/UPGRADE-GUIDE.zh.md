# Sluice 服务器升级部署指南（授权与付费版本）

> 本文档写给执行部署的人或 AI 助手（例如 ChatGPT）。请**逐步执行、每步核对输出**，遇到与预期不符的情况就停下来报告，不要猜测或跳过。

## 官网访问统计与后台运营数据（迁移 14）

账户服务启动时应用第 14 号迁移（新表 `site_stats`，不改已有数据）；网关新增访问计数。部署步骤同下文：先备份数据库，再同步网站和服务二进制，然后重启两个服务。

1. 生成一个共享密钥（`openssl rand -base64 32`），只写进服务器配置，不要打印到聊天或日志：
   - Docker：`deploy/.env` 加 `STATS_SECRET=...`（`compose.yaml` 会同时传给 account 和 gateway）。
   - systemd：新建 `/etc/sluice/stats.env`，内容 `STATS_SECRET=...`，权限 `600`、属主同 `sluice.env`；两个服务的单元文件已改为读取它，更新单元文件后 `systemctl daemon-reload`。
   - 两边的值必须相同；不设则不统计，其余功能不受影响。
2. 可选：`GEOIP_DB` 指向一个 MaxMind 格式的国家数据库（如 GeoLite2-Country.mmdb）。不设时用内置数据库，只区分中国大陆与其他地区。Docker 构建现在会复制 `resources/geoip-cn.mmdb`，从仓库根目录构建即可。
3. 验证：
   - 打开几个官网页面，约 1 分钟后后台“官网访问”出现今日访客；网关日志没有 `site stats rejected` / `not delivered`。
   - `curl -s -o /dev/null -w '%{http_code}' -X POST https://域名/api/v1/internal/site-stats` 应为 `400`（网关拒绝外部访问内部接口）。
   - `sqlite3 accounts.db 'pragma user_version'` 为 `14`。
4. 隐私政策已同步更新（`website/privacy.html`）。上线前的访问没有记录，统计从部署时开始。
5. 回滚：旧版账户服务不认识第 14 号迁移但不受影响（`site_stats` 只是多出的表）；去掉 `STATS_SECRET` 即停止统计。

## 2.0.3 配套模板与签名 GeoSite（2026-11-26）

所有者已于 2026-11-26 要求发布 2.0.3；本节模板与签名 GeoSite 随安装包、官网和更新源一起部署。服务端源码没有变化，沿用现有服务二进制与数据库，不重启服务。完整应用发布步骤见 `docs/release.md` 第 0 节；本节保留配套数据的校验值、上传顺序与回滚方法。设计与发布流程见 `docs/release.md`“只更新智能配置模板”和 `docs/development.md` 规划 H。

### 背景

- 新模板版本 `2026112501`，头部 `# sluice-template-min-app: 2.0.3`：线上 2.0.2 会继续用自带模板，不受影响；2.0.3 起使用。所以这次直接全量发布，不带 `# sluice-template-rollout:`。
- 新增 `geosite.dat` 与 `geosite.dat.sig`：2.0.3 的智能配置从这里读签名的 GeoSite 数据库（`sluice:geosite`），取不到或校验失败时回退到 GitHub 上的 MetaCubeX。发布前已用这份数据库经 `scripts/check-templates.py` 核对两套模板共 67 个主机的路由，全部通过。
- 所有文件都用发布（Sparkle）Ed25519 密钥签名，内核用 `resources/sparkle-public-key.txt` 校验。

### 1. 待上传的文件

在所有者的 Mac 上已生成并验证（2026-11-26，`deploy/downloads/templates/`，该目录不进 Git）：

| 文件 | 字节 | SHA-256 |
| --- | --- | --- |
| `geosite.dat` | 4357159 | `ae35a23f40a8e0486f0ed1723780ba6805a9f917a51ff30441eb2c41f688244c` |
| `geosite.dat.sig` | 89 | `d5308369f6e5afaa5af5f5ab3cfa58037b780c464a88116f0fe677dd59357847` |
| `smart-cn.yaml` | 6187 | `8c4da4e46e9e14ebea2f9f106dc1cd0f28bb0ac6eb1a5f5bda9b9338a7f57134` |
| `smart-cn.yaml.sig` | 89 | `919d92f15701723965a6af1ab2a19adcae7ab0c1397115dccbc2e12ae437ddb0` |
| `smart-global.yaml` | 6184 | `fca25e3bb958703d4934a155676ffca0fa0be19fc4fc9fdbca471ec874f1bb8d` |
| `smart-global.yaml.sig` | 89 | `53b0a2e3ff561c9350e5e22a60266d806985cfcf464ba43ef71d031bf59ed21b` |

先在本机核对：

```bash
shasum -a 256 deploy/downloads/templates/*
```

不在那台 Mac 上、或校验值对不上时，**不要手改文件**，在有签名密钥（`~/.config/sluice/sparkle_private.key`）和已构建 `apps/macos`（提供 Sparkle 的 `sign_update`）的机器上，于 `main` 最新提交重新生成：

```bash
SPARKLE_ED_KEY_FILE=~/.config/sluice/sparkle_private.key scripts/publish-templates.sh deploy/downloads
```

脚本会下载最新 geosite.dat、核对路由，失败就什么都不写。重新生成后 geosite.dat 及其签名的校验值会与上表不同（上游每天更新），两份模板与其签名应与上表一致；以重新生成的为准，并把新的校验值记进 `docs/development.md` 的开发记录。

### 2. 部署前检查（服务器上）

按 `AGENTS.md` 与 `deploy/README.md`“Pre-deployment cleanup”：

```bash
df -h / /data
pgrep -fl 'cargo|rustc' || echo "no build running"
mountpoint -q /srv/sluice/downloads && echo mounted
ls -la /srv/sluice/downloads/templates/
```

确认没有正在运行的构建、下载目录已挂载、数据盘剩余空间远大于 5 MB；只清理已确认无用的失败构建残留和传输临时文件，不动当前与回滚版本、数据库、备份和下载包。然后备份现有模板目录，供回滚：

```bash
cp -a /srv/sluice/downloads/templates /root/sluice-upgrade-backups/templates-$(date -u +%Y%m%dT%H%M%SZ)
```

### 3. 上传

先传 GeoSite 再传模板（客户端拿到模板时，它核对过的数据库已经在线）：

```bash
rsync -az deploy/downloads/templates/geosite.dat deploy/downloads/templates/geosite.dat.sig root@SERVER:/srv/sluice/downloads/templates/
rsync -az deploy/downloads/templates/smart-cn.yaml deploy/downloads/templates/smart-cn.yaml.sig deploy/downloads/templates/smart-global.yaml deploy/downloads/templates/smart-global.yaml.sig root@SERVER:/srv/sluice/downloads/templates/
```

### 4. 验证

```bash
for f in geosite.dat geosite.dat.sig smart-cn.yaml smart-cn.yaml.sig smart-global.yaml smart-global.yaml.sig; do
  curl -fsS https://sluice.top/downloads/templates/$f | shasum -a 256 | sed "s|-|$f|"
done
curl -fsSI https://sluice.top/downloads/templates/geosite.dat | grep -iE '^(HTTP|content-length|cache-control)'
curl -fsS https://sluice.top/downloads/templates/smart-cn.yaml | sed -n 2,4p
```

预期：六个校验值与第 1 步一致；`geosite.dat` 返回 200、`Content-Length: 4357159`（重新生成时以新文件为准）、`Cache-Control: no-cache`；`smart-cn.yaml` 第 2–4 行是 `# sluice-template-version: 2026112501`、`# sluice-template-min-app: 2.0.3`、`# sluice-template-renames: Telegram=社交, 社交媒体=社交`。服务进程不需要重启，两个服务的状态应保持不变。

### 5. 回滚

模板只会被 2.0.3 及以上使用，回滚一般不需要。如必须撤回：把第 2 步的备份复制回 `/srv/sluice/downloads/templates/`，并删除新增的 `geosite.dat`、`geosite.dat.sig`（2.0.3 会回退到 MetaCubeX）。注意客户端不接受版本号比已用版本低的模板：已经拿到 `2026112501` 的 2.0.3 会继续用它，要真正撤回内容须发布一个版本号更高、内容为旧模板的新版本（见 `docs/release.md`）。

### 6. 交付

把第 4 步的输出和备份路径记进 `docs/development.md` 开发记录，并把规划 H 第 1 项标为已完成。

## 守护审核与升级报价的接口变化

部署包含本轮修复的账户服务时，仍按下文先备份数据库、同步网站、再重启服务；启动会按 `user_version` 顺序应用授权流水、订单报价修订号和账号 ID 高水位迁移（第 11–13 号）。高水位包含已删除账号留下的试用记录，不改现有账号 ID。

- 主机发现不再因三个设备上报而自动发布；设备数只是审核参考。已发布的主机保留。管理员在后台“守护主机审核”里批准或拒绝，通过现有 `POST /api/v1/admin/guard` 写入 `companion` 的 `active` / `retired` 状态；拒绝后后续上报不能恢复它。
- 升级订单绑定报价时的授权流水修订号。其后发生购买、退款、管理员调整或延长，确认付款返回 409，订单保持未付款，须新建报价；迁移前未付款的升级订单也须重新创建。普通叠加订单不受影响。
- 密钥轮换会在写入事务中复验会话与密钥；轮换中的会话如果被撤销，不能覆盖恢复后的密钥。设备发起轮换时保留该设备及其已占座位。

回滚到不认识这些迁移的旧账户服务，会恢复旧的自动发布、升级结算和账号 ID 分配行为；如需恢复迁移前的数据库，先停止写入，并使用升级前的备份和相应版本，保留升级后的数据库供核对。接口详情见 `website/AUTH.md`。

## 此前的增量升级：出口守护共享清单版本（已完成，2.0.1/2.0.2 部署时已验证线上守护清单 ETag/304 正常，供参考）

适用于线上已经运行授权与付费版本（`/api/v1/license/public-key` 能正常返回）的服务器。**不需要重新生成任何密钥，也不需要新增环境变量**；按本节操作即可，第 0–9 节是首次上线授权版本时的完整流程，供参考和回滚使用。

本次服务器端的变化：

- 账户服务新增出口守护共享清单（`server/src/guard.rs`）。数据库在启动时**自动迁移**（第 10 号迁移，新增 `guard_items`、`guard_reports`、`guard_revision` 三张表，不改动已有的表和数据）。
- 账户服务每次启动时，把网站目录里的 `guard/presets.json` 合并进清单：Docker 部署读 `/srv/website/guard/presets.json`，systemd 部署读 `/srv/sluice/website/guard/presets.json`，都会自动找到；也可以用可选变量 `GUARD_SEED` 指定其他路径。
- 新接口：`GET /api/v1/guard/presets`（清单，带 `ETag`，未变化时返回 304）、`POST /api/v1/guard/reports`（设备提交发现）、`GET` / `POST /api/v1/admin/guard`（管理员查看、加入或废弃条目）。
- 网关：转发 `If-None-Match` 请求头，以及 `ETag`、`Cache-Control` 响应头。
- systemd 单元 `deploy/systemd/sluice-account.service` 增加了一行 `GUARD_SEED`。服务器上的单元不更新也能正常工作（会自动找到上述路径），可以不改。
- 仍然部署静态文件 `website/guard/presets.json`：旧版应用和服务器暂时不可用时，应用都读这个文件。

步骤（命令细节与第 2–7 节相同，按服务器实际的部署方式 A 或 B 执行）：

1. 按第 2 节确认部署方式和 `$REPO`。记下当前运行的提交，回滚时要用：

   ```bash
   cd $REPO && git log --oneline -1
   ```

2. 按第 3 节**备份数据库**，文件名用 `backup-pre-guard-$(date +%F).db`，确认大小大于 0。
3. 拉取代码：`cd $REPO && git status --short`（有未提交改动先报告），然后 `git pull --ff-only origin main`。`git log --oneline -5` 里应能看到 `a37670c`（共享清单）和它之后说明以 `Never serve an empty guard list` 开头的提交；只有前者时不要部署，先报告。
4. **不要修改** `.env` / `sluice.env`，本次没有必须新增的变量。
5. 按第 6 节重新构建并重启：
   - Compose：`docker compose -f deploy/compose.yaml up -d --build`。网站目录会随镜像一起更新。
   - systemd：重新 `cargo build --release`、安装两个二进制，`rsync` 整个 `website/` 目录到 `SITE_DIR`（通常是 `/srv/sluice/website/`），再重启 `sluice-account` 和 `sluice-gateway`。**先同步网站目录再重启账户服务**，账户服务启动时才能读到最新的 `guard/presets.json`。
6. 查看账户服务日志（Compose：`docker compose -f deploy/compose.yaml logs --tail=80 account`；systemd：`sudo journalctl -u sluice-account -n 80 --no-pager`）：
   - 应有一行 `guard presets: merged N entries from …`，N 大于 0（第一次部署时是几百条，之后重启通常为 0）。
   - **不应**出现 `no guard preset seed found`、`could not read`，也不应有迁移错误。如果出现，停下来报告，并检查网站目录里是否有 `guard/presets.json`、账户服务能否读取它。
7. 验证：

   ```bash
   curl -fsS https://sluice.top/api/v1/health                                  # {"ok":true}
   curl -fsS https://sluice.top/api/v1/license/public-key                      # key 与升级前相同
   curl -fsS https://sluice.top/api/v1/guard/presets | head -c 300; echo       # 以 {"presets":{… 开头，含 "revision" 和 "chatgpt"
   E=$(curl -fsS -D - -o /dev/null https://sluice.top/api/v1/guard/presets | awk -F': ' 'tolower($1)=="etag"{print $2}' | tr -d '\r'); echo "$E"   # 形如 "g1"（网关不接受 HEAD 请求，所以不用 curl -I）
   curl -s -o /dev/null -w '%{http_code}\n' -H "If-None-Match: $E" https://sluice.top/api/v1/guard/presets   # 304
   curl -s -o /dev/null -w '%{http_code}\n' -X POST https://sluice.top/api/v1/guard/reports -H 'content-type: application/json' -d '{"device":"x","items":[]}'   # 400（安装编号太短，不写入数据）
   curl -s -o /dev/null -w '%{http_code}\n' https://sluice.top/api/v1/admin/guard   # 401（未登录）
   curl -fsSI https://sluice.top/guard/presets.json | head -1                  # 200（静态备用清单）
   ```

   第三条如果返回 503，说明清单是空的（账户服务没读到 `presets.json`），回到第 6 步检查。这时应用会自动改读静态清单，不会清空设备上的守护。
   不要用真实的设备编号和应用测试 `POST /api/v1/guard/reports`：符合厂商前缀的应用会立即发布给所有设备。
8. 由所有者在一台装有新版 Sluice 的 Mac 上确认：出口守护页“保护选项”里有“共享发现”开关；“日志”页筛选 `egress guard`，10 分钟内没有读取清单失败的记录。
9. 向所有者报告：部署的提交号、备份位置、第 6 步日志里 `merged N entries` 的 N、第 7 步每项结果、`public-key` 是否与升级前一致。

回滚：`git checkout <第 1 步记下的提交>` 后按同样方式重新构建。新加的三张表不影响旧版本运行，一般不需要恢复数据库。回滚后，新版应用读不到 `/api/v1/guard/presets`，会自动改读静态的 `/guard/presets.json`，守护继续工作。

## 此前的增量升级：`6cf484d`（已完成，供参考）

线上已经运行授权与付费版本（`dddf802`，0.1.2）。如果服务器已经部署过 `dddf802`（`/api/v1/license/public-key` 能正常返回），**只需按本节操作**，不需要重新生成任何密钥，也没有新增环境变量；第 0–9 节是首次上线授权版本时的完整流程，供参考和回滚使用。

本次包含的提交：`cb1f511`（帮助页、管理后台增强、审计修复）和 `6cf484d`（新的付款二维码）。

- 账户服务：每台 Mac 只能免费试用一次（新表 `trial_devices`，启动时自动迁移）；订单状态变更改为原子操作，重复确认收款会返回 409；订单号变为 8 位随机码；注册时先做人机验证与限流，再判断邮箱是否已注册。
- 管理接口：订单搜索与分页（`/api/v1/admin/orders?q=&offset=`）、导出 `/api/v1/admin/orders.csv`、结束账户所有会话（`DELETE /api/v1/admin/accounts/{email}/sessions`）。
- 网站：新增 `help.html`；管理后台新增搜索、刷新、导出 CSV、加载更多、结束会话；修复手机上验证码框超出页面；付款二维码换为 `assets/payment-alipay.png` 新图。

步骤（命令细节与第 2–7 节相同，按服务器实际的部署方式 A 或 B 执行）：

1. 按第 2 节确认部署方式和 `$REPO`。
2. 按第 3 节**备份数据库**，文件名用 `backup-pre-6cf484d-$(date +%F).db`，确认大小大于 0。
3. 拉取代码：`cd $REPO && git status --short`（有未提交改动先报告），然后 `git pull --ff-only origin main`，`git log --oneline -1` 应为 `6cf484d` 或更新。
4. **不要修改** `.env` / `sluice.env`，本次没有新变量。
5. 按第 6 节重新构建并重启（Compose：`docker compose -f deploy/compose.yaml up -d --build`；systemd：重新 `cargo build --release`、安装二进制，并 `rsync` 整个 `website/` 目录后重启）。
6. 检查服务器上 `website/assets/payment-alipay.png` 的权限为可读（`ls -l`，应为 `-rw-r--r--`），否则网关读不到图片。
7. 验证：

   ```bash
   curl -fsS https://sluice.top/api/v1/health                       # {"ok":true}
   curl -fsS https://sluice.top/api/v1/license/public-key           # key 与升级前相同
   curl -fsSI https://sluice.top/help.html | head -1                # 200
   curl -fsSI 'https://sluice.top/assets/payment-alipay.png?v=4' | head -1   # 200
   curl -s -o /dev/null -w '%{http_code}\n' https://sluice.top/api/v1/admin/orders.csv   # 401（未登录）
   curl -s -o /dev/null -w '%{http_code}\n' -X POST https://sluice.top/api/v1/orders -H 'content-type: application/json' -d '{"seats":1}'   # 401，不能是 503
   ```

   账户服务日志中不应出现迁移错误。浏览器中由所有者确认：帮助页中英文正常；账户页创建订单后显示新的二维码（无蓝色边框）；管理后台的搜索、导出 CSV 可用。
8. 向所有者报告：部署的提交号、备份位置、第 7 步每项结果、`public-key` 是否与升级前一致。

回滚：`git checkout dddf802` 后按同样方式重新构建。新加的 `trial_devices` 表不影响旧版本运行，一般不需要恢复数据库。

## 0. 背景

- 线上站点：`https://sluice.top`，部署在一台香港 Ubuntu 服务器上，已经在运行旧版本（网站 + 账户服务 + 网关 + Caddy）。
- 本次要上线提交 `5b7e485`（GitHub 私有仓库 `qingyanzh/Sluice` 的 `main` 分支），新增：
  - 授权与付费：14 天试用、年费方案（1 台 ¥36 / 2 台 ¥60 / 3 台 ¥72）与终身方案（¥108 / ¥180 / ¥216，可叠加台数或补差价升级）、设备名额、Ed25519 签名的授权令牌、反激活
  - 订单与管理后台（`/admin.html`，以及 `/api/v1/admin/*`）
  - 按 IP 限制验证码发送次数，可选 Cloudflare Turnstile 人机验证
  - 应用更新源改为 `https://sluice.top/downloads/appcast.xml`
- 数据库会**自动迁移**（启动时根据 `PRAGMA user_version` 增加新表和字段），旧账户保留，并在第一次使用时自动获得试用期。
- 架构：

```
互联网 ─▶ Caddy :443 ─▶ sluice-gateway :8080 ─┬─ website/、downloads/
                                               └─ /api ─▶ sluice-account :8081 ─▶ SQLite、SMTP
```

## 1. 安全规则（必须遵守）

1. **不要**把任何密钥（`SERVER_SECRET`、`LICENSE_SIGNING_KEY`、SMTP 密码、Turnstile 密钥）打印到聊天、日志或提交到 Git。只写进服务器上的 `.env` / `sluice.env`，权限设为 `600`。
2. **升级前先备份数据库**（第 3 步），备份成功后才能继续。
3. **不要**修改或重新生成已有的 `SERVER_SECRET`：改了会让所有人退出登录。
4. `LICENSE_SIGNING_KEY` 生成一次后**永久保持不变**，并另外安全保存一份（例如密码管理器）。丢失或更换后，已发布的应用全部无法验证授权。
5. 不要删除 Docker volume（`accounts`、`caddy-data`），不要执行 `docker compose down -v`、`docker system prune --volumes`。
6. 只有一个账户服务实例（限流数据存在内存中）。

## 2. 确认当前部署方式

登录服务器后执行：

```bash
docker compose ls 2>/dev/null; docker ps --format '{{.Names}}\t{{.Image}}' 2>/dev/null
systemctl list-units 'sluice-*' --no-pager 2>/dev/null
```

- 能看到 `account`、`gateway`、`caddy` 容器 → 按 **A. Docker Compose** 执行。
- 能看到 `sluice-account.service`、`sluice-gateway.service` → 按 **B. systemd** 执行。
- 两者都没有 → 停下来报告。

生产网关的下载目录 `/srv/sluice/downloads`、构建缓存 `/opt/sluice-build`、历史发布目录 `/opt/sluice-releases` 和升级回滚备份 `/root/sluice-upgrade-backups` 都绑定挂载到 `/data` 下。开始上传、构建或备份前，用 `mountpoint -q` 检查要写入的挂载点。网站和账户数据库分别继续使用 `/srv/sluice/website` 和 `/var/lib/sluice/accounts.db`。磁盘布局和开机挂载方式见[部署文档](README.md#production-data-disk)。

找到仓库所在目录（下文称 `$REPO`），例如：

```bash
find / -maxdepth 4 -name compose.yaml -path '*deploy*' 2>/dev/null
```

## 3. 备份数据库

**A. Docker Compose：**

```bash
cd $REPO
docker compose -f deploy/compose.yaml exec account sluice-account backup /data/backup-pre-license-$(date +%F).db
docker compose -f deploy/compose.yaml cp account:/data/backup-pre-license-$(date +%F).db ~/
ls -lh ~/backup-pre-license-*.db
```

**B. systemd：**

```bash
sudo -u sluice /usr/local/bin/sluice-account backup /var/lib/sluice/backup-pre-license-$(date +%F).db
sudo cp /var/lib/sluice/backup-pre-license-$(date +%F).db ~/ && ls -lh ~/backup-pre-license-*.db
```

（如果 `DATABASE_PATH` 不同，先看 `/etc/sluice/sluice.env` 或 systemd 单元里的路径。）备份文件大小应大于 0。

## 4. 获取新代码

仓库是私有的。任选一种：

- 服务器上已有 Git 仓库且能拉取：

  ```bash
  cd $REPO && git fetch origin && git status --short
  ```

  如果 `git status` 显示服务器上有未提交的本地改动（`deploy/.env` 被 `.gitignore` 忽略，不算），先报告，不要覆盖。然后：

  ```bash
  git checkout main && git pull --ff-only origin main
  git log --oneline -1    # 应为 5b7e485 或更新
  ```

- 服务器无法访问 GitHub 私有仓库：请仓库所有者在自己的电脑上执行
  `rsync -az --exclude target --exclude .build --exclude deploy/.env ./ 服务器:$REPO/`，或提供一个只读的 GitHub Deploy Key。**不要**索要所有者的 GitHub 密码。

## 5. 更新配置（新增变量）

生成授权签名私钥（只生成一次）：

```bash
openssl rand -base64 32
```

**A. Docker Compose**：编辑 `$REPO/deploy/.env`（已有的变量保持不变），追加：

```ini
# 授权签名私钥：上一步生成的值，永久不变，另外安全保存一份
LICENSE_SIGNING_KEY=<生成的值>
# 可以打开管理后台的邮箱，逗号分隔（这些邮箱需要先在网站注册账户）
ADMIN_EMAILS=<所有者提供的邮箱>
# 用户创建订单后看到的付款说明，例如：支付宝转账至 xxx，备注填写订单号
PAYMENT_INSTRUCTIONS=<所有者提供的文字>
# 可选：Cloudflare Turnstile，两个都留空表示关闭
TURNSTILE_SITE_KEY=
TURNSTILE_SECRET=
CODES_PER_IP_HOUR=10
TRIAL_DAYS=14
```

```bash
chmod 600 $REPO/deploy/.env
```

注意：新的 `compose.yaml` 要求必须设置 `LICENSE_SIGNING_KEY`，否则 `docker compose` 会直接报错退出，这是预期行为。

**B. systemd**：把同样的变量追加到 `/etc/sluice/sluice.env`（`sudo chmod 600`）。

`ADMIN_EMAILS`、`PAYMENT_INSTRUCTIONS` 的内容需要向仓库所有者确认，不要自己编。

## 6. 构建并重启

**A. Docker Compose：**

```bash
cd $REPO
docker compose -f deploy/compose.yaml config >/dev/null && echo config-ok
docker compose -f deploy/compose.yaml up -d --build
docker compose -f deploy/compose.yaml ps
docker compose -f deploy/compose.yaml logs --tail=50 account gateway
```

构建 Rust 需要几分钟。日志里**不应**出现 `LICENSE_SIGNING_KEY is not set`；如果出现，说明变量没有传进容器，检查 `.env`。

**B. systemd：**

```bash
cd $REPO/server && cargo build --release
sudo install -m 0755 target/release/sluice-account target/release/sluice-gateway /usr/local/bin/
sudo rsync -a --delete $REPO/website/ /srv/sluice/website/
sudo systemctl restart sluice-account sluice-gateway
sudo systemctl status sluice-account sluice-gateway --no-pager
sudo journalctl -u sluice-account -n 50 --no-pager
```

（网站目录以服务器上 `SITE_DIR` 的实际值为准。）

## 7. 验证

```bash
curl -fsS https://sluice.top/healthz                    # ok
curl -fsS https://sluice.top/api/v1/health              # {"ok":true}
curl -fsS https://sluice.top/api/v1/plans               # 年费 3600 / 6000 / 7200、终身 10800 / 18000 / 21600（单位：分），trial_days 14
curl -fsS https://sluice.top/api/v1/config              # turnstile_site_key 为 null 或你设置的值
curl -fsS https://sluice.top/api/v1/license/public-key  # {"alg":"Ed25519","key":"..."}
curl -fsSI https://sluice.top/pricing.html | head -1    # 200
curl -fsSI https://sluice.top/admin.html | head -1      # 200
curl -fsSI https://sluice.top/downloads/appcast.xml | head -1   # 若已运行 site-release.sh 则为 200
```

在浏览器中检查（可让所有者操作）：

1. 打开 `https://sluice.top/pricing.html`，三个方案正常显示。
2. 用旧账户登录 → 我的账户：应显示「试用中」和剩余天数，「购买或续费」区域可以创建订单，订单下方显示付款说明。
3. 用 `ADMIN_EMAILS` 中的账户登录 → 我的账户 → 「打开管理后台」：能看到统计、订单、账户、操作日志。对测试订单点「确认收款」后，该账户授权应变为「已授权」、有效期 365 天，并收到邮件。测试完可以在后台对该订单「退款」恢复。

**重启服务后再执行一次 `public-key` 请求，确认返回的 key 不变**（变了说明签名私钥没有正确配置）。

## 8. 交付给所有者

### 下单返回“付费购买暂未开放，请勿转账”时

该提示可能来自生产服务器 `/etc/caddy/Caddyfile` 中独立于仓库的 `@payments_disabled` 规则：它直接拦截 `POST /api/v1/orders` 并返回 `503 payments_disabled`，请求不会到达账户服务。`GET /api/v1/plans` 正常不代表下单已开放；管理员身份也不会触发此限制。

2026-11-05 已按所有者开放购买的要求移除该拦截，原配置备份为服务器 `/etc/caddy/Caddyfile.pre-purchases-20261105-171350`。仓库 `deploy/Caddyfile` 原本不包含该规则。后续部署应检查服务器实际配置，修改前备份，运行 `caddy validate --config /etc/caddy/Caddyfile`，通过后 `systemctl reload caddy`。

不携带登录凭据请求 `POST /api/v1/orders` 应返回账户服务的 `401 unauthorized`，不能返回 `503 payments_disabled`。此检查不会创建订单。已登录用户再通过账户页创建待付款订单，扫码后由管理员确认收款生效。

完成后向所有者报告：

1. 当前部署的提交号（`git log --oneline -1`）。
2. 备份文件的位置。
3. `GET /api/v1/license/public-key` 返回的 `key` 值（这是**公钥**，可以公开）。所有者打包应用时需要：
   `LICENSE_PUBLIC_KEY=<这个值> scripts/build-app.sh`
   不设置的话，打出来的应用不会验证授权。
4. 提醒所有者另外安全保存 `LICENSE_SIGNING_KEY`（私钥，不要发在聊天里）。
5. 第 7 步每项检查的结果。

## 9. 出问题时回滚

```bash
cd $REPO && git checkout 995da0e   # 上一个版本
```

然后把第 3 步的备份恢复为数据库（新版本的迁移加了表和字段，旧版本也能读取，一般不需要恢复；只有数据损坏时才恢复）：

- Compose：`docker compose -f deploy/compose.yaml stop account`，把备份复制进 `accounts` volume 替换 `/data` 下的数据库文件（文件名以 `DATABASE_PATH` 为准），再 `up -d --build`。旧版 `compose.yaml` 不需要 `LICENSE_SIGNING_KEY`。
- systemd：停止 `sluice-account`，用备份替换 `/var/lib/sluice/accounts.db`，用旧代码重新构建安装后启动。

回滚后再次执行第 7 步前两项检查，并报告原因和日志。

## 附：仍需人工完成的事

- 支付渠道尚未接入：用户付款后，由管理员在后台「确认收款」开通授权。
- 已安装旧版应用的用户需要手动下载安装一次新版（之后的更新会自动推送）。
- 发布新版应用时，在仓库所有者的 Mac 上运行打包和 `scripts/site-release.sh`，再把 `deploy/downloads` 同步到服务器。
