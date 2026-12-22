# 发布流程

怎么打包、签名和发布一个版本。服务器上的步骤在 [`deploy/UPGRADE-GUIDE.zh.md`](../deploy/UPGRADE-GUIDE.zh.md)，当前状态在 `development.md`。打包、发布和部署都要用户明确要求才执行。

<!-- toc -->
- [0. 发布一个版本的可执行清单](#0-发布一个版本的可执行清单)
- [1. Developer ID 证书](#1-developer-id-证书)
- [2. App 专用密码与 Team ID](#2-app-专用密码与-team-id)
- [3. Sparkle 密钥与更新源](#3-sparkle-密钥与更新源)
- [4. GitHub Release 工作流](#4-github-release-工作流)
- [5. 许可证公钥](#5-许可证公钥)
- [6. 打包细节](#6-打包细节)
- [7. 账号扩展的独立发布](#7-账号扩展的独立发布)
- [8. Network Extension 构建与签名](#8-network-extension-构建与签名)
- [发布历史](#发布历史)
<!-- /toc -->

## 0. 发布一个版本的可执行清单

在仓库根目录按顺序执行，每步核对输出，异常就停下来报告。先把 `V` 设为用户指定的版本号。

只发布 Apple 芯片（arm64）与 Intel（x86_64）两种安装包，没有通用包。目前是 ad-hoc 签名、未公证，下载页要如实写明首次打开的确认步骤。

### 0.1 改版本号

1. `Cargo.toml` 的 `version`（唯一依据），并更新 `Cargo.lock` 里 `sluice` 包的版本。
2. `apps/macos/Tunnel/Info.plist` 的 `CFBundleShortVersionString`。

打包脚本用 `SLUICE_VERSION` 把同一个版本写进内核（`build.rs`），不用另外同步。官网写的最低系统版本要与 `apps/macos/Package.swift` 的部署目标一致，`site-release.sh` 不改这几处：`website/index.html` 的 `home.meta`、`website/download.html` 的 `dl.r1v`、`website/assets/i18n.js` 的同名英文条目。

### 0.2 验证

发布门槛：

1. GitHub 的 `Gate` 对发布提交全部通过，结果写进发布历史。
2. 本机另跑两项（快照基线只在本机）：

   ```bash
   node --test website/tests/*.test.js
   (cd apps/macos && swift test --filter PageSnapshotTests)
   ```

3. 改动涉及增强模式、路由、DNS、IPv6 或辅助程序时，重跑对应的虚拟机用例（`scripts/vm/run-t86.sh`，IPv6 加 `--test ipv6`）。同一份源码已有的虚拟机结果可以复用。
4. 列出与本版改动相关的未验证项（`development.md`“需要真机确认”），不为空时由用户决定是否发布，并写进发布历史。

不在日常电脑上跑 `checks.sh build`，它会启动真实内核（`acceptance.md` 第 2 节）。

### 0.3 打包两份 DMG

```bash
LICENSE_PUBLIC_KEY=$(curl -fsS https://sluice.top/api/v1/license/public-key \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["key"])') \
RELEASE_BUILD=1 VERSION="$V" scripts/build-dmgs.sh
```

产物是 `dist/Sluice-$V-{apple-silicon,intel}.dmg`。有 Developer ID 时加 `SIGN_IDENTITY="Developer ID Application: …"`。

两份安装包共用一个构建号（UTC 时间戳，可用 `BUILD_NUMBER` 固定）。Sparkle 按构建号比较新旧，两包不一致会让用户反复收到同一版本的更新提示；重新打包后要重做第 0.4 节。

### 0.4 生成更新源与网站版本号

```bash
SPARKLE_ED_KEY_FILE=~/.config/sluice/sparkle_private.key \
VERSION="$V" scripts/site-release.sh deploy/downloads
```

脚本先挂载两份 DMG 核对许可证公钥，再复制安装包、写 `SHA256SUMS`、生成并签名两份更新源、更新网站的版本号、文件名、大小和资源链接的 `?v=`。公钥不一致、缺少密钥或签名失败时停止，已发布的更新源不变。

改动后的网页与版本文件、发布文档放进同一个提交。

### 0.5 部署

按部署指南第 1 节判断这次要做哪几项，只做对应的步骤。

### 0.6 部署后核对

部署指南第 3.6 节，服务端有变化时再加第 5.5 节。最后在“发布历史”加一行。

### 0.7 只更新智能配置模板

模板与应用各自发布，应用发布默认沿用线上的模板。首次部署，或要和应用一起发布时，在第 0.4 节加 `PUBLISH_TEMPLATES=1`。

1. 改 `scripts/templates.py` 并提高 `VERSION`（`yyyymmddNN`，客户端不接受更低的版本）；合并或改名组时在 `RENAMES` 写上旧名。运行 `python3 -I scripts/templates.py`，再跑 `cargo test --lib -- profile_import smart templ`。
2. `TEMPLATE_ROLLOUT=10 scripts/publish-templates.sh`：下载 GeoSite（或用 `GEOSITE_FILE=` 指定），核对两套模板的路由，通过后签名写入 `deploy/downloads/templates/`。
3. 按部署指南第 4 节上传并核对。
4. 观察没有问题后，不带 `TEMPLATE_ROLLOUT` 再发布一次，推给全部安装。要撤回时，用更高的版本号发布旧内容。

## 1. Developer ID 证书

需要付费的 Apple Developer Program 账号，只有 Account Holder 能创建。

1. 钥匙串访问 →「证书助理」→「从证书颁发机构请求证书…」，存储到磁盘。
2. 在 <https://developer.apple.com/account/resources/certificates/add> 选 **Developer ID Application**，上传请求文件，下载 `.cer` 并导入钥匙串。
3. 在「我的证书」里把它导出为 `.p12`，设一个密码。
4. `base64 -i DeveloperID.p12 | pbcopy`，用于第 4 节的 `MACOS_CERT_P12`。

## 2. App 专用密码与 Team ID

- App 专用密码：<https://account.apple.com> →「登录与安全」，用于 `notarytool`。
- Team ID：<https://developer.apple.com/account> 的 Membership 页面，10 位字母数字。

## 3. Sparkle 密钥与更新源

- **公钥**：[`resources/sparkle-public-key.txt`](../resources/sparkle-public-key.txt)，打包时写入 `Info.plist`，可用 `SPARKLE_ED_PUBLIC_KEY` 覆盖。
- **私钥**：只在发布机的登录钥匙串（账户 `ed25519`）、`~/.config/sluice/sparkle_private.key`（权限 `600`）和 CI Secret 里，不提交、不上传。**丢失后已安装的版本无法再验证更新**，只能让用户手动下载新版。需要重新生成时用 Sparkle 的 `generate_keys`。
- **取用顺序**：`SPARKLE_ED_PRIVATE_KEY`、`SPARKLE_ED_KEY_FILE`、本机钥匙串。
- 它与服务器上签发许可证的 `LICENSE_SIGNING_KEY` 是两把不同的密钥。

更新源按硬件区分：`appcast-arm64.xml` 与 `appcast-x86_64.xml`，Rosetta 下也按硬件选择。两份的版本和构建号必须相同。`appcast.xml` 只是给早期客户端的占位，没有安装项。

网关读取 `appcast-arm64.xml` 的最大构建号，经 `X-Sluice-Latest-Build` 通知在线客户端，文件一变就生效，所以**先上传并校验安装包，最后才上传更新源**。

## 4. GitHub Release 工作流

推送 `v*` tag 触发 [`release.yml`](../.github/workflows/release.yml)：核对许可证公钥、测试、打包、签名、公证、生成更新源，最后创建 GitHub Release。tag 带 `-`（如 `v1.0.0-rc1`）时标为 pre-release。它**不更新官网**，官网仍按第 0.4、0.5 节发布。

在仓库 Settings → Secrets and variables → Actions 配置：

| 类型 | 名称 | 内容 | 缺少时 |
| --- | --- | --- | --- |
| Secret | `LICENSE_PUBLIC_KEY` | `https://sluice.top/api/v1/license/public-key` 返回的 `key` | 构建前失败 |
| Secret | `MACOS_CERT_P12`、`MACOS_CERT_PASSWORD` | 第 1 节的 base64 与密码 | ad-hoc 签名 |
| Secret | `APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_PASSWORD` | 第 2 节 | 不公证 |
| Secret | `SPARKLE_ED_PRIVATE_KEY` | 第 3 节的私钥 | 更新源不签名，客户端会拒绝 |
| Variable | `SPARKLE_ED_PUBLIC_KEY` | 可选，覆盖仓库里的公钥 | 用仓库里的公钥 |

工作流跑完不等于安装包可以分发：上线前核对签名、公证状态和更新源签名。

## 5. 许可证公钥

应用里没有公钥或公钥无法解析时，会进入 `unchecked`，不校验许可证。因此打包把公钥当作必需项：`scripts/ci/license_key.py` 在构建前、写好 `Info.plist` 后、封装 DMG 前各查一次（严格 base64，解码后 32 字节），`site-release.sh` 发布前再挂载 DMG 与线上公钥比对。

- 开发包用 `ALLOW_UNLICENSED_BUILD=1` 显式跳过；`RELEASE_BUILD=1` 禁止跳过。
- 应用侧不再加判断：它只能读同一个脚本写的 `Info.plist`，分不出正式包与开发包。改用 Developer ID 签名并公证后，再评估应用侧是否改为拒绝。

## 6. 打包细节

开发包：

```bash
ALLOW_UNLICENSED_BUILD=1 scripts/build-dmg.sh
```

- 可选环境变量写在 `scripts/build-app.sh` 开头。
- 两个架构共用 `dist/Sluice.app`，不要并发打包。封装前会核对主程序、内核、Helper、菜单栏程序和小组件都只有指定架构。
- 菜单栏程序嵌在 `Contents/Library/LoginItems/SluiceMenuBar.app`，小组件嵌在 `Contents/PlugIns/SluiceWidget.appex`，版本号、构建号和签名身份都与主应用一致。
- 小组件在 App 沙盒里，只读 `~/Library/Application Support/Sluice/Widgets/`。它的入口必须是 `_NSExtensionMain`（`Package.swift`），否则系统加载时崩溃，小组件库里也看不到。

## 7. 账号扩展的独立发布

ChatGPT 与 Claude 的账号扩展不随应用更新，有自己的下载目录和清单。DMG 的“扩展”文件夹里也有一份，供本地安装。

1. 分架构构建。官网仍提供 2.1.8（macOS 14），在线清单由所有版本共用，所以扩展以 macOS 14 为目标，**不能用 DMG 里的那份**：

   ```sh
   cd apps/macos
   swift build -c release --product SluiceCodexExtension --arch arm64 \
     --scratch-path /tmp/codex-arm64 -Xswiftc -target -Xswiftc arm64-apple-macosx14.0
   swift build -c release --product SluiceCodexExtension --arch x86_64 \
     --scratch-path /tmp/codex-x86_64 -Xswiftc -target -Xswiftc x86_64-apple-macosx14.0
   vtool -show-build <产物> | grep minos   # 14.0
   ```

2. 签名：正式版本用与主应用相同的 Team ID 并公证。签名后不能再改文件，清单里记了 SHA-256 与大小。
3. 生成下载文件与清单（Claude 扩展构建 `SluiceClaudeExtension`，并加 `--extension claude-desktop`）：

   ```sh
   python3 scripts/release-codex-extension.py --version <版本> \
     --arm64 <arm64 产物> --x86_64 <x86_64 产物> --output /tmp/sluice-extension-release
   ```

4. 上传到 `https://sluice.top/extensions/codex-desktop/`（Claude 是 `claude-desktop/`）：先传二进制，再传 `manifest.json`，保留旧文件。
5. 上线前执行 T-41 至 T-45。

应用只信任这个主机和路径，拒绝跨来源重定向、超大内容和摘要或签名错误的文件；安装失败保留原版本。

## 8. Network Extension 构建与签名

```sh
LICENSE_PUBLIC_KEY=… NETWORK_EXTENSION=1 scripts/build-app.sh
```

系统扩展放在 `Contents/Library/SystemExtensions/dev.sluice.Sluice.Tunnel.systemextension`。必须设置 `SIGN_IDENTITY`、`TEAM_ID`、`APP_PROVISIONING_PROFILE` 和 `TUNNEL_PROVISIONING_PROFILE`，缺一项脚本就停止：带这些受限权限的 ad-hoc 应用会被 macOS 拒绝启动，即使 `codesign --verify` 通过。没有证书时用默认打包，由辅助程序提供增强模式。

目前只验证到编译和链接，真实行为见 `acceptance.md`。

## 发布历史

每次都做的核对（镜像完整性、版本与构建号、架构、公钥、签名、校验和、上线顺序、健康接口与更新源）不逐条记录。“测试”一栏的两个数是内核与 Swift 选定测试的通过数。

| 版本 | 日期 | 发布提交 | 构建号（UTC） | 测试与未验证项 | 回滚备份（`/root/sluice-upgrade-backups/`） | Apple 芯片包 SHA-256 |
| --- | --- | --- | --- | --- | --- | --- |
| 3.0.5 | 2026-12-20 | 基于 `3d75af0e`，应用构建自 `8148bce4` | `20261220112247` | 虚拟机离线 CI 通过；未实测：真实账号接口、额度阈值单位与账期 | `release-3.0.5`、`server-3d75af0e2e66812dcaa1bedd8ea20bf1e6bf7a79` | `e581725891667f68036a7c422b5a18bf0e1ed88cea99d225a429340a7f402286` |
| 3.0.4 | 2026-12-18 | 基于 `a218583` | `20261218173232` | 虚拟机离线 CI 通过；只改界面。未实测：真实窗口切页计时 | `release-3.0.4` | `547430e80f6b42b96d702c1a19f1b78fced25986a1494ee3c4e1654f0122c6af` |
| 3.0.3 | 2026-12-18 | 基于 `cdbcd8a` | `20261218074028` | 虚拟机离线 CI 通过；只改界面、菜单栏与小组件。未实测：菜单栏与小组件的真机桌面，3.0.1 表格闪退未复现 | `release-3.0.3` | `d6471dbb67e88a4d4898d4ee1c046e468287ad6dd9b691e1c12517fa13b743c4` |
| 3.0.2 | 2026-12-17 | 基于 `c59d869` | `20261217194139` | 虚拟机离线 CI 通过；只改界面。未实测：菜单栏与小组件新外观 | `release-3.0.2` | `58a97d870443c89f3659154212d1f13d9853b2bc98b6a3d34d316823b177cde5` |
| 3.0.1 | 2026-12-17 | 基于 `ac38d27` | `20261217150227` | 虚拟机离线 CI 通过；T-86 未重跑。最低系统改为 macOS 26.1 | `release-3.0.1` | `24f458615f9a4b8651a452b980d23b652868b6edb9e68be1b6ecceb756c421f5` |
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
