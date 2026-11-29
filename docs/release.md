# 发布流程

当前正式发布版本为 `2.1.4`，官网提供 Apple 芯片、Intel 和通用安装包，并通过三个 Sparkle 签名更新源分发。应用目前使用 ad-hoc 签名，尚未完成 Apple 公证，下载页应如实说明首次打开时的确认步骤。

推送 `v*` tag 会触发 [`.github/workflows/release.yml`](../.github/workflows/release.yml)：

1. 用 `scripts/build-dmg.sh`（`UNIVERSAL=1`）构建 arm64 + x86_64 通用版 Rust 内核与 Sluice.app，版本号取自 tag（`v1.2.3` → `CFBundleShortVersionString=1.2.3`），`CFBundleVersion` 取 UTC 时间戳（Sparkle 用它比较新旧）；
2. 有证书 secrets 时用 Developer ID 签名（hardened runtime，见 `apps/macos/Entitlements/`），否则 ad-hoc 签名；
3. 有 Apple ID secrets 时 `notarytool submit --wait` 公证并 `stapler staple`；
4. 生成 `appcast.xml`，有 `SPARKLE_ED_PRIVATE_KEY` 时用 EdDSA 签名；
5. 创建 GitHub Release，附上 DMG 与 appcast，release notes 自动生成，并注明签名/公证状态。

tag 中带 `-`（如 `v1.0.0-beta1`）会被标为 pre-release。App 的 `SUFeedURL` 默认指向
`https://sluice.top/downloads/appcast.xml`；GitHub Release 附件不会自动同步到该站点，网站发布需运行 `scripts/site-release.sh` 并同步下载目录。测试版不要同步到正式更新源。
App 每天自动检查一次更新，也可以通过应用菜单或菜单栏的「检查更新…」手动检查。此外网关在每个 `/api` 响应上带 `X-Sluice-Latest-Build`（读 `appcast.xml` 里最大的 `sparkle:version`，文件变化即生效，无需重启或另行操作），应用本来就在发的请求（守护清单每 10 分钟、授权每小时）看到比自己新的构建号就立即让 Sparkle 检查，在线的安装约 10 分钟内得知。所以**发布更新源就等于通知全部在线安装**：安装包没传完不要上传 `appcast*.xml`。响应头只决定何时检查，提供和安装什么仍只看签名的更新源。

官网发布会生成三个独立签名的更新源：`appcast-arm64.xml` 使用 Apple Silicon 包，`appcast-x86_64.xml` 使用 Intel 包，`appcast.xml` 保留通用包供旧版兼容。包含架构选择逻辑的新版应用在检查更新时根据硬件选择更新源，Intel 包在 Rosetta 下运行也选择 Apple Silicon 更新源；自定义和旧 GitHub 更新源保持原样。0.1.12 及更早的已安装版本仍使用通用包，需先升级到包含此逻辑的版本，之后才能获得分包收益。官网手动下载继续提供三种安装包。

运行 `scripts/site-release.sh` 后，应将三个 `appcast*.xml`、`SHA256SUMS` 和三份 DMG 一起部署，先上传安装包，再发布更新源。三个源的版本和构建号必须一致，网关对三个更新源均返回 `Cache-Control: no-cache`。所有包签名成功后脚本才替换更新源，任一签名失败均保留原更新源。`site-release.sh` 同时调用 `scripts/publish-templates.sh`，把 `resources/templates/` 的智能配置模板和 GeoSite 数据库连同用同一把 Ed25519 发布密钥做的签名（`<名称>.yaml.sig`、`geosite.dat.sig`）写入 `downloads/templates/`，随下载目录一起同步。模板不随应用版本走，平时按下面“只更新智能配置模板”单独发布。模板需要新内核时，提高 `scripts/templates.py` 的 `MIN_APP`，旧版应用会继续用内置模板。网关对 `/downloads/templates/` 返回 `Cache-Control: no-cache`。可运行 `python3 scripts/ci/test-appcasts.py` 验证分包和签名失败处理；真实发布还需核对三个包各自的 Ed25519 签名、长度和下载校验和。

所有 secrets 都是可选的：缺哪一组就跳过对应步骤，构建本身总能完成。

## 0. 发布一个版本的可执行清单

> 供执行发布的人或 AI 助手照做；每步执行完核对输出，异常就停下来报告。

一次发布依次是：**改版本号 → 本地验证 → 打包三条 DMG → 生成官网更新源 → 部署到网关**。

### 0.1 改版本号

版本号以根目录 `Cargo.toml` 的 `version` 为准，以下两处必须一致：

1. `Cargo.toml` → `version = "0.1.14"`
2. `apps/macos/Tunnel/Info.plist` → `CFBundleShortVersionString` = `0.1.14`

`scripts/build-app.sh` 会把发布版本（`VERSION` 环境变量，缺省取 `Cargo.toml`）通过
`SLUICE_VERSION` 戳进 Rust 内核（`build.rs` 读取），因此内核的崩溃报告、`Sluice/<版本>` 请求头都会
与应用一致，无需额外操作。同步更新 `Cargo.lock` 中的 `sluice` 包版本及 README 当前版本；检查与官网文件生成完成后统一提交。

### 0.2 验证

发布源码应通过 GitHub `CI` 的 `build`、`server`；Actions 不可用时，按以下分工各检查一次，复用同一份源码和构建缓存：

```bash
cargo deny check
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
(cd apps/macos && swift test --skip 'MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|NodeLibraryMigrationCoreTests|ProxyChainTests')
(cd server && cargo deny check)
node --test website/tests/*.test.js
python3 scripts/ci/test-appcasts.py
# 以下只在目标 Linux 上执行，不再在 macOS 重复服务端测试：
(cd server && cargo test --locked && cargo clippy --locked --all-targets -- -D warnings && cargo build --locked --release)
```

遵守 `development.md` 的本机约束：日常电脑上的 Swift 检查排除会启动真实内核的七组测试（`MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|NodeLibraryMigrationCoreTests|ProxyChainTests`，传给 `swift test --skip`），保留快照与隔离测试。真实网络接管在虚拟机或专用机验收，并记录未验证项。

打包脚本本身会编译 release 内核，不再预先重复 `cargo build --release`。同一源码已有相关虚拟机验收记录时可复用，不为每次改版本号重跑整套联网测试；涉及权限或路由的新改动仍需相应验证。打包、Linux 构建和已完成 DMG 的上传可以重叠；全部校验通过后才切换线上版本。只改网站或应用且服务端源码未变时，复用服务端二进制、不重启服务。本次 2.1.4 含服务端代码变更，需要重建并重启；数据库仍为 schema 15，不执行额外迁移，仅验证副本兼容性、备份及原有数据。

### 0.3 打包三条 DMG（约 20–40 分钟）

需要内嵌授权公钥，否则打出的应用不校验授权：

```bash
LICENSE_PUBLIC_KEY=$(curl -fsS https://sluice.top/api/v1/license/public-key \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["key"])') \
VERSION=0.1.14 scripts/build-dmgs.sh
```

产物：`dist/Sluice-0.1.14-{apple-silicon,intel,universal}.dmg`，默认 ad-hoc 签名；有 Developer ID
时追加 `SIGN_IDENTITY="Developer ID Application: …"`（配套 `TEAM_ID` 与两个
`*_PROVISIONING_PROFILE`，用于 `NETWORK_EXTENSION=1`）。

> `build-dmgs.sh` 会把**同一个** `BUILD_NUMBER`（UTC 时间戳，可用环境变量 `BUILD_NUMBER` 固定）写进
> 三条 DMG；Sparkle 用这个构建号（`<sparkle:version>`）而不用「0.1.14」来比较新旧。若三条包各自
> 取了不同构建号，安装非最后一个架构的包后 appcast 会一直高于已装构建号，出现“刚升完又提示升级
> 同一版本”的循环。改完版本号后如果只重打包，务必用新的 `BUILD_NUMBER` 重新 `site-release`。

### 0.4 生成官网更新源（deploy/downloads + 网站版本号）

```bash
SPARKLE_ED_KEY_FILE=~/.config/sluice/sparkle_private.key \
VERSION=0.1.14 scripts/site-release.sh deploy/downloads
```

这一步会：把三份 DMG 拷进 `deploy/downloads/`、写 `SHA256SUMS`、生成并签名
`appcast.xml` / `appcast-arm64.xml` / `appcast-x86_64.xml`，同时更新
`website/download.html`、`website/index.html`、`website/assets/i18n.js` 里的版本号和 `?v=` 缓存参数。
改动后的网页文件要与版本文件、发布文档统一提交推送。只暂存本次相关文件，保留无关的未跟踪文件；以该提交生成服务器源码归档，避免重复提交和构建。

### 0.5 部署到网关服务器

每次部署前都先检查服务器磁盘空间及构建进程，清理已确认无用的失败构建残留、过期编译缓存和传输临时文件。正在使用的缓存、当前和回滚版本、数据库与备份、下载包及独立扩展文件必须保留。清理后重新检查 `df -h / /data` 和两个服务的状态，再开始上传；操作边界见[部署文档](../deploy/README.md#pre-deployment-cleanup)。

服务器用 systemd 运行 `sluice-account` / `sluice-gateway`，静态文件按请求从磁盘读取：

- 网站：`/srv/sluice/website`
- 下载目录（DMG + appcast + SHA256SUMS）：`/srv/sluice/downloads`，绑定挂载自数据盘上的 `/data/sluice/downloads`。

上传前在网关上运行 `mountpoint -q /srv/sluice/downloads`，确认下载目录已挂载。服务器上的构建缓存、历史发布目录和升级回滚备份也使用数据盘，路径和挂载配置见[部署文档](../deploy/README.md#production-data-disk)。

**仅应用/内核变更时**（`server/`、`website/` 无代码变化），只需两步，无需重编服务或切库：

```bash
scp dist/Sluice-0.1.14-*.dmg root@SERVER:/srv/sluice/downloads/
rsync -az deploy/downloads/templates/ root@SERVER:/srv/sluice/downloads/templates/
rsync -az --delete --exclude=/extensions/ website/ root@SERVER:/srv/sluice/website/
scp deploy/downloads/appcast*.xml deploy/downloads/SHA256SUMS root@SERVER:/srv/sluice/downloads/
```

**只更新智能配置模板**（不发应用）：

1. 改 `scripts/templates.py`，提高 `VERSION`（`yyyymmddNN`，只能增大：客户端不接受比已用版本低的模板）；合并或改名组时在 `RENAMES` 写上旧名。运行 `python3 -I scripts/templates.py` 重新生成，跑 `cargo test --lib -- profile_import smart templ`。
2. `TEMPLATE_ROLLOUT=10 scripts/publish-templates.sh`：下载最新 geosite.dat（或 `GEOSITE_FILE=` 指定），用它跑 `scripts/check-templates.py` 核对两套模板的路由，通过后签名写入 `deploy/downloads/templates/`。
3. 部署：`rsync -az deploy/downloads/templates/ root@SERVER:/srv/sluice/downloads/templates/`，然后 `curl -fsS https://sluice.top/downloads/templates/smart-cn.yaml | head -3` 核对版本。
4. 观察没有问题后，不带 `TEMPLATE_ROLLOUT` 再发布一次（版本号不变），推给全部安装。要撤回时，发布一个版本号更高、内容为旧模板的版本。

**当 `server/src`、`server/Cargo.toml` 变化**（账户/网关服务或数据库迁移）时，才需要按
[`deploy/README.md`](../deploy/README.md) 的 systemd 流程重建两个二进制、备份并切换数据库后重启。

### 0.6 验证

```bash
curl -fsS https://sluice.top/api/v1/health                       # {"ok":true}
curl -fsS https://sluice.top/downloads/appcast.xml | head -5      # 版本为 0.1.14
curl -fsSI https://sluice.top/downloads/Sluice-0.1.14-apple-silicon.dmg | head -1  # 200
(cd dist && shasum -a 256 Sluice-0.1.14-*.dmg)                   # 与 SHA256SUMS 一致
```

从网关以外的网络完整下载一份 DMG，记录用时并核对 SHA-256。若网关本机下载很快、公网下载慢且 `ss -ti` 显示频繁重传，参见[安装包下载的 TCP 调优](../deploy/README.md#installer-download-throughput)。

## 1. 创建 Developer ID 证书

需要付费的 Apple Developer Program 账号（Account Holder 才能创建 Developer ID 证书）。

1. 打开「钥匙串访问」→ 菜单「证书助理」→「从证书颁发机构请求证书…」，填邮箱，选「存储到磁盘」，得到 `.certSigningRequest`。
2. 登录 <https://developer.apple.com/account/resources/certificates/add>，选 **Developer ID Application**，上传 CSR，下载 `.cer` 并双击导入钥匙串。
3. 在钥匙串「我的证书」里找到 `Developer ID Application: 你的名字 (TEAMID)`，右键 → 导出为 `.p12`，设一个密码。
4. 转成 base64：

   ```bash
   base64 -i DeveloperID.p12 | pbcopy
   ```

## 2. App 专用密码与 Team ID

- 在 <https://account.apple.com> →「登录与安全」→「App 专用密码」生成一个，用于 `notarytool`。
- Team ID 在 <https://developer.apple.com/account> 的 Membership 页面，10 位字母数字。

## 3. 生成 Sparkle 密钥

```bash
cd apps/macos && swift package resolve
.build/artifacts/sparkle/Sparkle/bin/generate_keys            # 生成并存入登录钥匙串，打印公钥
.build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle_private.key   # 导出私钥
```

当前项目使用的 Sparkle 公钥记录在 [`resources/sparkle-public-key.txt`](../resources/sparkle-public-key.txt)，构建脚本会自动写入 Info.plist 的 `SUPublicEDKey`。如需轮换密钥，先生成新密钥并更新该文件，再重新发布应用；已经安装的旧版本仍只能验证旧公钥签名的更新。
私钥只保存在发布机的钥匙串或受保护的 CI Secret 中。导出文件应设为 `600`，不要提交到 Git、网站服务器或安装包。服务器上的 `LICENSE_SIGNING_KEY` 是授权令牌密钥，与 Sparkle 密钥无关。
**私钥丢失后已安装的版本将无法再验证更新**，只能让用户手动下载新版。

本机发布示例：

```bash
install -d -m 700 ~/.config/sluice
apps/macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys -x ~/.config/sluice/sparkle_private.key
chmod 600 ~/.config/sluice/sparkle_private.key
SPARKLE_ED_KEY_FILE=~/.config/sluice/sparkle_private.key scripts/site-release.sh
```

### 当前密钥记录（2026-11-05）

- Sparkle 公钥：`tJAxk0C8nykMC9auPvoBStvcz8K9nIV9bwNnuwOz+TY=`。
- 发布机：当前 Mac，登录钥匙串账户 `ed25519`（由 Sparkle `generate_keys` 管理）。
- 本机私钥备份：`/Users/aurora/.config/sluice/sparkle_private.key`，文件权限 `600`、父目录权限 `700`。文档只记录路径，不记录私钥内容。
- 首次嵌入该公钥的版本：`0.1.1`，构建号 `2026110501`。此前未嵌入公钥的安装包需要用户手动下载新版，之后才能验证签名更新。
- 该密钥用于 Sparkle 安装包签名，独立于服务器 `/root/sluice-secrets/license-signing-key.env` 中的授权签名密钥。

`scripts/site-release.sh` 按环境变量 `SPARKLE_ED_PRIVATE_KEY`、文件 `SPARKLE_ED_KEY_FILE`、本机钥匙串的顺序选择签名方式。缺少密钥或签名失败时停止发布，不再生成未签名的 appcast。更新源构建号默认读取已打包应用，后续构建默认使用 UTC 时间戳，保证版本比较递增。

## 4. 在 GitHub 中配置

仓库 Settings → Secrets and variables → Actions：

| 类型 | 名称 | 内容 |
| --- | --- | --- |
| Secret | `MACOS_CERT_P12` | 第 1 步的 base64 字符串 |
| Secret | `MACOS_CERT_PASSWORD` | 导出 `.p12` 时设的密码 |
| Secret | `APPLE_ID` | Apple 账号邮箱 |
| Secret | `APPLE_TEAM_ID` | Team ID |
| Secret | `APPLE_APP_PASSWORD` | App 专用密码 |
| Secret | `SPARKLE_ED_PRIVATE_KEY` | `sparkle_private.key` 的内容 |
| Variable | `SPARKLE_ED_PUBLIC_KEY` | `generate_keys` 打印的公钥 |

只设证书两项：签名但不公证；再加 Apple 三项：签名 + 公证；什么都不设：ad-hoc 签名，release notes 会提示用户右键打开。
`SPARKLE_ED_PUBLIC_KEY` 可以覆盖仓库公钥；未设置时使用 `resources/sparkle-public-key.txt`。GitHub Actions 仍需要单独配置私钥 Secret。

## 5. 发布新版本

`scripts/build-app.sh` 会把发布版本（`VERSION` 环境变量或 tag）通过 `SLUICE_VERSION` 戳进 Rust
内核，因此内核的崩溃报告、`Sluice/<版本>` 请求头都与应用版本一致；不设 `VERSION` 时内核回退到
`Cargo.toml` 的 `version`。仍建议每次发布把根目录 `Cargo.toml` 的 `version` 同步到 tag，作为无
环境变量的裸构建的兜底，避免出现应用与内核版本串不一致的情况。

```bash
git checkout main && git pull
git tag v0.2.0
git push origin v0.2.0
```

在 Actions 页面等 Release workflow 完成，Release 页面即出现 `Sluice-0.2.0.dmg` 和 `appcast.xml`。
建议先推一个 `v0.2.0-rc1` 之类的 pre-release 验证，确认无误后删掉：

```bash
gh release delete v0.2.0-rc1 --cleanup-tag --yes
```

## 本地构建

```bash
VERSION=0.2.0 scripts/build-dmg.sh
```

默认打包必须同时生成三份 DMG：`Sluice-0.2.0-intel.dmg`（x86_64）、`Sluice-0.2.0-apple-silicon.dmg`（arm64）和 `Sluice-0.2.0-universal.dmg`（arm64 + x86_64）。`scripts/build-dmgs.sh` 负责依次构建并校验这三份产物；`scripts/build-dmg.sh` 是日常入口。单独发布工作流仍可显式设置 `UNIVERSAL=1`，生成发布用通用版 `Sluice-0.2.0.dmg`。

可选环境变量见 `scripts/build-app.sh` 开头的注释；设置 `SIGN_IDENTITY="Developer ID Application: …"` 即可在本地用正式证书签名。

`scripts/build-app.sh` 使用与主应用相同的 release 配置和架构参数构建 `SluiceMenuBar`，并嵌入
`Sluice.app/Contents/Library/LoginItems/SluiceMenuBar.app`。它是仅驻留菜单栏的辅助应用
（`LSUIElement=true`，标识符 `dev.sluice.Sluice.MenuBar`，最低系统版本 macOS 14），由主应用启动，
用于在其他应用全屏时显示菜单栏菜单；版本号与构建号均与主应用一致。辅助应用使用相同的签名身份和
签名选项，在主应用之前签名，最后一并通过 `codesign --verify --deep --strict` 验证。

## Codex 账号扩展的独立发布

“ChatGPT账号管理”使用独立的 Codex 账号扩展程序，不嵌入主应用；构建应用不会自动部署扩展下载源。只有用户明确要求发布或打包时才执行本节的签名、产物准备和部署命令。普通开发可运行 `cd apps/macos && swift test --filter Codex`，不会修改个人 Codex 登录。

显式发布时，分别构建所需架构（也可构建同一个通用二进制），对 `SluiceCodexExtension` 签名。正式版本使用与 Sluice 主应用相同的 Developer ID / Team ID，并按现有发布流程完成分发所需的公证；本地开发可用 ad-hoc 签名，仅用于本地安装验证。签名后不要修改二进制，因为清单包含最终文件的 SHA-256 与大小。

```sh
cd apps/macos
swift build -c release --product SluiceCodexExtension --arch arm64
# 在独立输出目录构建 x86_64，避免覆盖上一架构的产物。
swift build -c release --product SluiceCodexExtension --arch x86_64 --scratch-path .build-codex-intel
```

`scripts/release-codex-extension.py` 接收已经构建、签名的文件，校验架构与签名，准备静态下载文件及清单，不构建应用或 DMG。例如在仓库根目录运行（路径替换为 `swift build --show-bin-path` 对应的实际签名产物）：

```sh
python3 scripts/release-codex-extension.py --version 1.0.0 \
  --arm64 /path/to/arm64/SluiceCodexExtension \
  --x86_64 /path/to/x86_64/SluiceCodexExtension \
  --output /tmp/sluice-codex-release
```

将输出目录部署到 `https://sluice.top/extensions/codex-desktop/`，先上传带版本与摘要的二进制，再上传 `manifest.json`；保留旧文件供正在进行的下载使用。该路径必须提供静态文件，不能回退到网站首页。清单格式是 `protocolVersion: 1`、`version` 与以 `arm64` / `x86_64` 为键的 `artifacts`，每项含 `url`、`sha256`、`size`。不支持的架构会明确报错，不下载另一架构的文件。

主程序仅信任此 HTTPS 主机和路径，拒绝跨来源重定向、超大内容及摘要/签名错误；正式签名的主程序还校验开发者 Team ID。安装失败保留原版本。临时签名构建的来源可信度依赖官方 HTTPS 和用户显式选择文件，不能视作正式 Developer ID 验证。上线前执行测试矩阵 T-41 至 T-45，尤其确认真实桌面重开后的账号及会话行为，不能用离线文件保留测试替代。

Claude 账号扩展复用上述安装与发布流程。构建目标改为 `SluiceClaudeExtension`，发布清单使用 `--extension claude-desktop`，下载地址为 `https://sluice.top/extensions/claude-desktop/manifest.json`：

```sh
python3 scripts/release-codex-extension.py --extension claude-desktop --version 0.1.17 \
  --arm64 /path/to/arm64/SluiceClaudeExtension \
  --x86_64 /path/to/x86_64/SluiceClaudeExtension \
  --output /tmp/sluice-claude-release
```

应用打包会在 `dist/Extensions/` 同时准备签名的两个账号扩展，DMG 的“扩展”文件夹提供本地安装文件。在线发布时只上传对应下载目录中的版本文件和清单，不需要更新应用下载源。

## Network Extension 构建与签名

```sh
NETWORK_EXTENSION=1 scripts/build-app.sh
```

构建会将 Rust staticlib 与 Swift Packet Tunnel provider 链接，并将系统扩展放入应用的 `Contents/Library/SystemExtensions/dev.sluice.Sluice.Tunnel.systemextension`。`MACOSX_DEPLOYMENT_TARGET` 默认为 `14.0`，确保原生依赖与应用部署目标一致。

正式签名需设置 `SIGN_IDENTITY`、`TEAM_ID`、`APP_PROVISIONING_PROFILE` 和 `TUNNEL_PROVISIONING_PROFILE`，使用匹配的证书及包含相应 Network Extension/System Extension 能力的配置文件。普通 ad-hoc 签名仅用于构建检查，不能证明系统可以批准扩展。

Network Extension 权限属于受限制权限，ad-hoc 签名的主应用携带这些权限会被 macOS 拒绝启动，即使 `codesign --verify` 通过。构建脚本会拒绝缺少正式签名参数或配置文件的扩展打包；本地安装使用默认的 `scripts/build-dmg.sh`，通过 helper 提供增强模式。

配置和运行行为见[用户指南](user-guide.md#network-extension-与-icmp)。当前已通过类型检查和静态库链接；签名安装、真实路由接管、其他 VPN 共存与睡眠唤醒仍需实际环境验证，记录统一维护在[测试矩阵](test-matrix.md#4-验证边界)。
