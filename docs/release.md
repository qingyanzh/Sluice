# 发布流程

已发布版本、构建号与接受的验证限制以本文件“发布历史”为准；工作区状态见 `development.md`。从本次流程调整起，只构建、签名和发布 Apple 芯片与 Intel 两种安装包；不再生成或上传通用 DMG，官网也只保留两个下载入口。应用目前使用 ad-hoc 签名，尚未完成 Apple 公证，下载页应如实说明首次打开时的确认步骤。

推送 `v*` tag 会触发 [`.github/workflows/release.yml`](../.github/workflows/release.yml)：

1. 构建前检查 Secret `LICENSE_PUBLIC_KEY` 有效且与线上公钥一致，验证一次源码，然后用 `scripts/build-dmgs.sh` 分别构建 arm64 和 x86_64 内核及应用，两包共用一个 `BUILD_NUMBER`；不再额外构建通用版，也不为 API 检查预编一份 release 内核；
2. 有证书 secrets 时用 Developer ID 签名（hardened runtime），否则 ad-hoc 签名；
3. 有 Apple ID secrets 时并行公证两包，两个任务都成功后才继续；
4. 共用 `generate-appcasts.py` 生成 `appcast-arm64.xml` 和 `appcast-x86_64.xml`，有 `SPARKLE_ED_PRIVATE_KEY` 时签名；
5. 创建 GitHub Release，附上两份 DMG、校验和及更新源，注明签名/公证状态。

tag 带 `-`（如 `v1.0.0-beta1`）时标为 pre-release，不同步到正式更新源。GitHub Release 附件不会自动同步到官网；网站发布仍需运行 `scripts/site-release.sh` 并同步下载目录。

应用按实际硬件选择官方更新源：`appcast-arm64.xml` 对应 Apple 芯片包，`appcast-x86_64.xml` 对应 Intel 包，Rosetta 下也按硬件选择。新包的 `SUFeedURL` 直接写入对应架构地址；已包含架构选择逻辑的旧安装会自动把原 `appcast.xml` 切换到正确地址，自定义更新源不变。原 `appcast.xml` 只保留没有安装项、带官网下载链接的兼容占位，不再发布通用包；不具备架构选择逻辑的早期客户端需从官网下载对应处理器版本安装一次。历史安装包与回滚文件保留，不做批量删除。

App 每天检查更新，也可手动检查。网关在 `/api` 响应中带 `X-Sluice-Latest-Build`，读取 `appcast-arm64.xml` 的最大构建号，文件变化即生效；官网更新日志也读该源。两份原生更新源必须有相同版本和构建号。**先上传并校验两包，再发布更新源**，避免提前通知在线客户端。网关对更新源返回 `Cache-Control: no-cache`。两个包都签名成功后脚本才替换任何更新源；签名失败保留之前的源和兼容占位。`python3 scripts/ci/test-appcasts.py` 检查分包、兼容占位和签名失败保护。

应用和智能配置模板按各自周期发布。`site-release.sh` 默认只准备两包、更新源、校验和与官网版本号，复用线上现有模板，不再每次应用发布都重新下载 GeoSite、重复检查 67 个主机路由并签名。模板或数据库确实更新时执行“只更新智能配置模板”，或显式设置 `PUBLISH_TEMPLATES=1` 一起准备；首次部署没有模板时也必须执行该步骤。模板的签名、版本门槛和路由检查保持不变。

### 发布路径的边界

| 路径 | 当前实际行为 | 发布前必须核对 |
| --- | --- | --- |
| `scripts/site-release.sh` | 先挂载两份 DMG，许可证公钥缺失、无效或与线上不一致就停止；缺少 Sparkle 私钥或签名失败就停止，不替换已发布更新源 | 两包版本/构建号、公钥、校验和及更新源签名 |
| GitHub Release 工作流 | 证书/公证配置缺失时跳过对应步骤；缺 Sparkle 私钥时允许生成未签名源，客户端会拒绝；许可证公钥取 Secret `LICENSE_PUBLIC_KEY`，缺失、无效或与 `https://sluice.top/api/v1/license/public-key` 不一致时在构建前失败 | 不能把工作流完成等同正式包可用；必须核对更新签名 |

许可证公钥缺失或无法解析时，应用进入 `unchecked`，不校验许可证。所以打包脚本把公钥当作必需项：`scripts/ci/license_key.py` 在构建前检查 `LICENSE_PUBLIC_KEY`（严格 base64，解码为 32 字节 Ed25519 公钥），写好 `Info.plist` 后、`build-dmg.sh` 封装已有应用前再各查一次，缺失或无效即失败。只有开发构建可以显式设置 `ALLOW_UNLICENSED_BUILD=1` 跳过；`RELEASE_BUILD=1`（Release 工作流与第 0.3 节）声明正式发布，禁止跳过。没有任何变量时缺公钥也失败，不存在默认跳过。回归在 `scripts/ci/test_license_key.py`。

应用侧的 `unchecked` 保持不变：应用只能读到同一个脚本写的 `Info.plist`，正式包与开发包（`swift run` 没有 `Info.plist`，`ALLOW_UNLICENSED_BUILD` 也是 release 配置编译）在运行时无从区分，再加一个由同一脚本写入的标记并不比构建门槛多一层独立保护；ad-hoc 签名的应用本可被本机用户改 `Info.plist` 后重签，客户端校验防的是发错包，不防设备所有者。发错包这一类由打包时的三处检查、`site-release.sh` 发布前的检查和回归拦住。“有公钥但解析不了”在应用里同样是 `unchecked`；构建与发布检查（严格 base64、32 字节）比应用的解析更严，独立审查用 1.6 万个变形样例比对过，没有检查放行而应用拒绝的值，所以这条路径现在进不了正式包，暂不另改应用。改用 Developer ID 签名并公证后，改 `Info.plist` 会破坏签名，届时重新评估应用侧是否改为拒绝。

<!-- toc -->
- [0. 发布一个版本的可执行清单](#0-发布一个版本的可执行清单)
- [1. 创建 Developer ID 证书](#1-创建-developer-id-证书)
- [2. App 专用密码与 Team ID](#2-app-专用密码与-team-id)
- [3. 生成 Sparkle 密钥](#3-生成-sparkle-密钥)
- [4. 在 GitHub 中配置](#4-在-github-中配置)
- [5. 发布新版本](#5-发布新版本)
- [本地构建](#本地构建)
- [Codex 账号扩展的独立发布](#codex-账号扩展的独立发布)
- [Network Extension 构建与签名](#network-extension-构建与签名)
- [发布历史](#发布历史)
<!-- /toc -->

## 0. 发布一个版本的可执行清单

> 供执行发布的人或 AI 助手照做；每步执行完核对输出，异常就停下来报告。

本节命令在仓库根目录执行。先把 `V` 设为用户指定的发布版本（不是历史示例版本），再执行相应步骤；未获发布指令时不要运行打包命令。

一次发布依次是：**改版本号 → 本地验证 → 打包两条 DMG → 生成官网更新源 → 部署到网关**。

### 0.1 改版本号

版本号以根目录 `Cargo.toml` 的 `version` 为准，以下两处必须一致：

1. `Cargo.toml` → `version = "<本版版本号>"`
2. `apps/macos/Tunnel/Info.plist` → `CFBundleShortVersionString` = `<本版版本号>`

`scripts/build-app.sh` 会把发布版本（`VERSION` 环境变量，缺省取 `Cargo.toml`）通过
`SLUICE_VERSION` 戳进 Rust 内核（`build.rs` 读取），因此内核的崩溃报告、`Sluice/<版本>` 请求头都会
与应用一致，无需额外操作。同步更新 `Cargo.lock` 中的 `sluice` 包版本及 README 当前版本；检查与官网文件生成完成后统一提交。

### 0.2 验证

发布源码应通过 GitHub `CI` 的 `build`、`server`；Actions 不可用时，按以下分工各检查一次，复用同一份源码和构建缓存：

```bash
cargo deny check
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
(cd apps/macos && swift test --skip 'MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|ProxyChainTests|PageSnapshotTests')
(cd apps/macos && swift test --filter PageSnapshotTests)
(cd server && cargo deny check && cargo test --locked && cargo clippy --locked --all-targets -- -D warnings)
node --test website/tests/*.test.js
python3 scripts/ci/test-appcasts.py
python3 scripts/ci/test-server-build.py
python3 scripts/ci/test-site-release.py
```

遵守 `acceptance.md` 第 2 节的本机约束：日常电脑上的 Swift 检查排除会启动真实内核的六组测试（`MainFlowTests|TakeoverLifecycleTests|GlobalNodeTestTests|AppBatchRegressionTests|NodeLibraryCoreTests|ProxyChainTests`，传给 `swift test --skip`），保留快照与隔离测试。
真实网络接管在虚拟机或专用机验收，并记录未验证项。
快照组单独启动测试进程，使夹具在 AppKit 缓存滚动条样式前设置与正式应用相同的浮动滚动条；两组一起覆盖完整的选定测试，不删除基准或放宽阈值。

**发布门槛**：CI 的 `build`、`server` 通过（CI 不可用时按 0.2 在本机跑同样的检查并写进发布记录）；本版的观感改动用户都已看过；本版改动涉及增强模式、路由、DNS、IPv6 或辅助程序时，重跑相应的虚拟机用例（`scripts/vm/run-t86.sh`，IPv6 加 `--test ipv6`）；列出本版的未验证项（`development.md`“需要真机确认”中与本版改动相关的），不为空时先告诉用户、由用户决定是否发布，并写进发布记录。

打包脚本本身会编译 release 内核，不再预先重复 `cargo build --release`。同一源码已有相关虚拟机验收记录时可复用，不为每次改版本号重跑整套联网测试；涉及权限或路由的新改动仍需相应验证。只改网站或应用且服务端源码未变时，不在服务器上构建、不重启服务。服务端有变化时 `deploy/build-server.py` 对源码、依赖、工具链、编译配置及两个二进制摘要一起校验；一致时直接复用，否则测试、Clippy、release 构建各执行一次。数据库只在迁移有新增时先在副本上验证。

### 0.3 打包两条 DMG（复用现有架构缓存）

必须内嵌授权公钥并声明正式发布（`RELEASE_BUILD=1`）；公钥缺失或无效时脚本在构建前停止，不会打出不校验授权的包：

```bash
LICENSE_PUBLIC_KEY=$(curl -fsS https://sluice.top/api/v1/license/public-key \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["key"])') \
RELEASE_BUILD=1 VERSION="$V" scripts/build-dmgs.sh
```

产物：`dist/Sluice-<本版版本号>-{apple-silicon,intel}.dmg`，默认 ad-hoc 签名；有 Developer ID
时追加 `SIGN_IDENTITY="Developer ID Application: …"`（配套 `TEAM_ID` 与两个
`*_PROVISIONING_PROFILE`，用于 `NETWORK_EXTENSION=1`）。

> `build-dmgs.sh` 会把**同一个** `BUILD_NUMBER`（UTC 时间戳，可用环境变量 `BUILD_NUMBER` 固定）写进
> 两条 DMG；Sparkle 用这个构建号（`<sparkle:version>`）而不用营销版本号来比较新旧。若两条包各自
> 取了不同构建号，安装非最后一个架构的包后 appcast 会一直高于已装构建号，出现“刚升完又提示升级
> 同一版本”的循环。改完版本号后如果只重打包，务必用新的 `BUILD_NUMBER` 重新 `site-release`。

### 0.4 生成官网更新源（deploy/downloads + 网站版本号）

```bash
SPARKLE_ED_KEY_FILE=~/.config/sluice/sparkle_private.key \
VERSION="$V" scripts/site-release.sh deploy/downloads
```

这一步会：把两份原生 DMG 拷进 `deploy/downloads/`、写 `SHA256SUMS`、生成并签名
`appcast-arm64.xml` / `appcast-x86_64.xml`，并将 `appcast.xml` 改为空的兼容占位，同时更新
`website/download.html` 的安装包名与大小、`website/index.html` 与 `website/assets/i18n.js` 的版本号，并把所有 `website/*.html` 里资源链接的 `?v=` 改为本次构建号。
改动后的网页文件要与版本文件、发布文档统一提交推送。只暂存本次相关文件，保留无关的未跟踪文件。

### 0.5 部署到网关服务器

按 [`deploy/UPGRADE-GUIDE.zh.md`](../deploy/UPGRADE-GUIDE.zh.md) 执行：先按它的第 1 节对比上次发布的提交，判断这次是只发应用、只改网站、只更新模板，还是服务端也有变化，只做对应的步骤。一次普通的应用发布是：部署前检查一条命令 → 上传两份安装包并在服务器上 `sha256sum -c` → 备份更新源 → 同步网站 → 最后上传校验和与更新源。`server/` 没有变化时不上传源码、不构建、不备份数据库、不重启服务。

**只更新智能配置模板**（不发应用）：

1. 改 `scripts/templates.py`，提高 `VERSION`（`yyyymmddNN`，只能增大：客户端不接受比已用版本低的模板）；合并或改名组时在 `RENAMES` 写上旧名。运行 `python3 -I scripts/templates.py` 重新生成，跑 `cargo test --lib -- profile_import smart templ`。
2. `TEMPLATE_ROLLOUT=10 scripts/publish-templates.sh`：下载最新 geosite.dat（或 `GEOSITE_FILE=` 指定），用它跑 `scripts/check-templates.py` 核对两套模板的路由，通过后签名写入 `deploy/downloads/templates/`。
3. 按部署指南第 4 节上传并核对。
4. 观察没有问题后，不带 `TEMPLATE_ROLLOUT` 再发布一次（版本号不变），推给全部安装。要撤回时，发布一个版本号更高、内容为旧模板的版本。

### 0.6 验证

部署指南第 3.6 节（服务端有变化时再加第 5.5 节）。从网关以外完整下载安装包只在用户反映下载慢时做，参见[安装包下载的 TCP 调优](../deploy/README.md#installer-download-throughput)。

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
| Secret | `LICENSE_PUBLIC_KEY` | `https://sluice.top/api/v1/license/public-key` 返回的 `key`（必需；缺失时 Release 失败） |

只设证书两项：签名但不公证；再加 Apple 三项：签名 + 公证；什么都不设：ad-hoc 签名，release notes 会提示用户右键打开。
`SPARKLE_ED_PUBLIC_KEY` 可以覆盖仓库公钥；未设置时使用 `resources/sparkle-public-key.txt`。GitHub Actions 仍需要单独配置私钥 Secret。

## 5. 发布新版本

正式发布按第 0 节执行，不再维护第二套发布步骤。版本以根目录 `Cargo.toml` 为准，tag 与 `VERSION` 应一致；用户要求创建 tag 后，推送 `v<本版版本号>` 才触发 GitHub Release。自动流程的缺口见“发布路径的边界”。

预发布 tag 可用 `v<本版版本号>-rc1`，只作为独立测试发布，不自动同步正式网站。保留测试产物和回滚材料；清理 Release 或 tag 必须有明确指令，不能作为例行发布的默认步骤。

## 本地构建

```bash
ALLOW_UNLICENSED_BUILD=1 VERSION="$V" scripts/build-dmg.sh   # 开发包：不校验许可证
```

正式包按第 0.3 节带 `LICENSE_PUBLIC_KEY` 与 `RELEASE_BUILD=1`。开发包不能拿去发布：`site-release.sh` 会挂载两份 DMG，要求其中的公钥与线上一致。

默认打包只生成两份 DMG：`Sluice-<本版版本号>-intel.dmg`（x86_64）和 `Sluice-<本版版本号>-apple-silicon.dmg`（arm64）。
`scripts/build-dmgs.sh` 依次构建并校验，`scripts/build-dmg.sh` 是日常入口；两个架构共用 `dist/Sluice.app`，不要并发执行应用组装。
显式 `BUILD_ARCH=arm64` 或 `x86_64` 可只构建一个架构；`UNIVERSAL=1` 或 `BUILD_ARCH=universal` 会立即报错；封装前还核对主程序、内核、Helper 和菜单栏程序均只有指定架构，防止旧通用应用混入分包。
Swift 默认构建已包含菜单栏程序，不再重复调用一次构建。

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
LICENSE_PUBLIC_KEY=… NETWORK_EXTENSION=1 scripts/build-app.sh
```

构建会将 Rust staticlib 与 Swift Packet Tunnel provider 链接，并将系统扩展放入应用的 `Contents/Library/SystemExtensions/dev.sluice.Sluice.Tunnel.systemextension`。`MACOSX_DEPLOYMENT_TARGET` 默认为 `14.0`，确保原生依赖与应用部署目标一致。

正式签名需设置 `SIGN_IDENTITY`、`TEAM_ID`、`APP_PROVISIONING_PROFILE` 和 `TUNNEL_PROVISIONING_PROFILE`，使用匹配的证书及包含相应 Network Extension/System Extension 能力的配置文件。普通 ad-hoc 签名仅用于构建检查，不能证明系统可以批准扩展。

Network Extension 权限属于受限制权限，ad-hoc 签名的主应用携带这些权限会被 macOS 拒绝启动，即使 `codesign --verify` 通过。构建脚本会拒绝缺少正式签名参数或配置文件的扩展打包；本地安装使用默认的 `scripts/build-dmg.sh`，通过 helper 提供增强模式。

配置和运行行为见[使用与配置参考](user-guide.md#network-extension-与-icmp)。当前已通过类型检查和静态库链接；签名安装、真实路由接管、其他 VPN 共存与睡眠唤醒仍需实际环境验证，记录统一维护在[测试矩阵](acceptance.md)。

## 发布历史

发布流程见 `docs/release.md` 第 0 节，服务器步骤见 `deploy/UPGRADE-GUIDE.zh.md`（2026-11-30 起按改动只做对应步骤）。
每次都做的核对不再逐条记录：两份原生 DMG 的镜像完整性、版本与构建号、架构、授权与更新公钥、代码签名、hardened runtime 和 Helper `RunAtLoad`；服务器上 `sha256sum -c` 核对安装包；按安装包 → 网站 → 更新源的顺序上线；健康接口、两份更新源与版本提醒的构建号、两包 HTTP 200 且大小一致。
服务端变化时另做二进制与数据库备份、迁移副本验证和接口检查。
按本机约定不安装应用、不更新 Helper。

| 版本 | 日期 | 发布提交（基于主线） | 构建号（UTC） | 测试（内核 / Swift 选定） | 回滚备份（`/root/sluice-upgrade-backups/`） | Apple 芯片包 SHA-256 |
| --- | --- | --- | --- | --- | --- | --- |
| 2.1.8 | 2026-12-01 | `2f55fd1`（`4a19e55`） | `20261201095350` | 749 / 856；隐私 6、IPv6 45，限制已接受 | `release-2.1.8` | `db4d66f33adc357da56df1ea14b4602b5737e49de5d67ea980e2a20e0ba33fa1` |
| 2.1.7 | 2026-11-30 | `4321af8`（`d2458a4`） | `20261130100046` | 744 / 850；VM 部分通过，限制已接受 | `release-2.1.7.urjbg6wr` | `afa9408514b58b46f00ff2dc2fc9f66c926f7dcb979a32b8bec8f231a2b1104a` |
| 2.1.6 | 2026-11-29 | `28a3ec7`（`13b83fb`） | `20261129163307` | 734 / 850；11 跳过，快照通过 | `release-2.1.6.ponfok3h` | `b1cdb8859070a2ea5fd857a894621679ea658992308f9c23f004c1c341312ca8` |
| 2.1.5 | 2026-11-29 | `15df853`（`c37aa17`） | `20261129124038` | 734 / 829；快照复跑通过 | `release-2.1.5.qikyfrw9` | `853de194435094c2fe22266967490aefed7d28ef1008283e2bd07b234aa24a54` |
| 2.1.4 | 2026-11-29 | `6df3341`（`6017cd3`） | `20261129112351` | 734 / 828；复用相关 VM 记录 | `release-2.1.4.y_fd1vh0` | `644fe4471aab1635d62f390551276eaf4c1f6eee5622e08c2bdee4a80ce38095` |
| 2.1.3 | 2026-11-29 | `6e674f9`（`2e28a53`） | `20261129092303` | 733 / 815；复用网络 VM 实测 | `release-2.1.3.cmcr51et` | `b4bf386c3316b2e246e42f7026382119d2d42570a3f86bbdc127ea5c93d2979d` |
| 2.1.2 | 2026-11-28 | `511269e`（`f15284e`） | `20261128195856` | 724 / 808；复用相关 VM 记录 | `release-2.1.2.cupw0r8l` | `8e7f5ac09ef9c8e0a2146c92acb06440da34926c9d494ae487afebbaef3d49cc` |
| 2.1.1 | 2026-11-28 | `c95a7ee`（`68ef6e3`） | `20261128140909` | 720 / 808；T-86 VM 通过 | `release-2.1.1.yvxlih3q` | `82069d74ad48b018db00936e224a07e56d726d4297798759e77069c09065a02e` |
| 2.0.6 | 2026-11-27 | `8d069b3`（`448df78`） | `20261127183404` | 750 / 806（动态 Token 页快照除外） | `release-2.0.6.fh0k3olw` | `bcdb69c70f1f6024359bef3b5c068159ce7d4f34714390819be39846bb04bf51` |
| 2.0.5 | 2026-11-27 | `891e8c3`（`8821cd4`） | `20261127055128` | 731 / 777 | `release-2.0.5.ljjt5gt0` | `8e725b557de6f26741d8248ba92c74eae69f977033776734580d866b64eb5901` |
| 2.0.4 | 2026-11-26 | `d9cd868`（`01d9a5c`） | `20261127043109` | 728 / 768 | `release-2.0.4.4toonn_h` | `d64a79f274b8720d92228ee203e8ac682284e67b1131035f2a033fa5e1ed050a` |
| 2.0.3 | 2026-11-26 | `c4b2d52`（`1527f99`） | `20261126131752` | 715 / 759 | `release-2.0.3.enpcazaj` | `3153a793f938a8a4f20da5f0ba994b37dd9edbef539eefc0947a7e6e97b7b5ca` |
| 2.0.2 | 2026-11-25 | `781176a`（`8b74eac`） | `20261125144044` | 705 / 755 | `release-2.0.2.ngszi5oi` | `0b77030257c77b8bfecc71ecd0dc1d5b19c4c2fc666f55b8813709b1b98161db` |
| 2.0.1 | 2026-11-24 | `4e38056`（`27a8767`） | `20261124155039` | 676 / 745 | `release-2.0.1.0fxezcno` | `8d5a5221a0a3a00538af79a22708c4d45ec35cab1e0c39281b353c6b105076e0` |

- **2.1.5**：流量与用量界面、单应用桌面卡片、倒计时修复；只发布两份原生包、取消通用包；发布与部署缓存提速，schema 15 不变。
- **2.1.4**：客户端与请求表修复、事件落盘、Helper 共用修复流程、七页后台正式版、守护审核过滤和版本提醒响应头；schema 15 不变。
- **2.1.3**：网络就绪闸门、唤醒后台更新、弹框与规则编辑、后台待办与授权状态、过期报价清理；schema 15 不变。
- **2.1.2**：隧道与 IPv6 阻断、守护误报、引导与提示、接管与设置窗口、官网访问统计（schema 15）及后台设计；精简重复检查、复用缓存并重叠构建与上传。
- **2.1.1**：内核降权、全账户断网保护、守护使用统计（schema 14）、可选扩展、新手引导、外部程序/HTTP2 节点、Claude 会话移动、旧逻辑清理。T-86 虚拟机复跑通过。
- **2.0.6**：问题提示、术语与界面、节点选项对照、Claude 共用 Code 会话、锁/事件驱动/依赖与网络读取优化；重新构建 Linux 服务并核验 schema 13 数据兼容性。
- **2.0.5**：配置包带本地订阅文件、诊断包应用日志、Helper 日志轮换、模板本地版本改名跟随、规则与节点体验修正、脚本 worker 描述符隔离、IP 与位置卡片等界面调整。模板与 GeoSite 沿用 2.0.3 发布的版本。
- **2.0.4**：PR #33 的界面调整与 PR #34 的 fake IP 统一还原。
- **2.0.3**：首次独立发布模板 `2026112501`（最低应用 2.0.3，改名映射 Telegram/社交媒体 → 社交）与签名 GeoSite（4,357,159 字节，SHA-256 `ae35a23f40a8e0486f0ed1723780ba6805a9f917a51ff30441eb2c41f688244c`）；Helper 协议 8 与 hardened runtime。打包时修正了签名脚本在 `pipefail` 下 `codesign -dv | grep -q` 的误报（先读入变量再判断）。服务器上清理了约 2.9 GB 过期 debug 测试缓存。
- **2.0.2**：服务器上删除约 2.6 GB 旧内核缓存。
- **2.0.1**：服务端数据库迁移 schema 10 → 13（先在真实数据库副本上验证，再停写、备份、迁移并逐字段复验）；备份另含 `pre-switch.db` 与 `post-migration.db`。
