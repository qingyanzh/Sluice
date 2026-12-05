# Muse 云电脑：Linux 协议与长跑执行手册

这是一份给 Muse 执行的任务书。目标是在独立 Linux 上留下可复核的协议互通、AnyTLS UDP 重复关联及真实 24／72 小时回环长跑证据。进度和结论仍只写在 [development.md](development.md)，本文件只维护执行方法。

<!-- toc -->
- [1. 接手范围](#1-接手范围)
- [2. 拉取、固定源码和预检](#2-拉取固定源码和预检)
- [3. 构建与参考程序](#3-构建与参考程序)
- [4. 两轮完整协议矩阵](#4-两轮完整协议矩阵)
- [5. AnyTLS UDP 重复关联与独立对照](#5-anytls-udp-重复关联与独立对照)
- [6. Linux 长跑采样适配是启动门槛](#6-linux-长跑采样适配是启动门槛)
- [7. 独立 24／72 小时与持续跟进](#7-独立-2472-小时与持续跟进)
- [8. 清理、回传与完成判定](#8-清理回传与完成判定)
<!-- /toc -->

## 1. 接手范围

用户提供的云电脑：Linux `7.0.0-44-generic`、x86_64、AMD EPYC 9D25（4 核）、7.7 GB 内存、150 GB 磁盘，`/home` 约 149 GB 可用。这是交接信息，执行前必须重新读取实际环境。

按顺序执行，避免构建和协议矩阵干扰长跑。macOS AnyTLS 历史超时已在 12-04 归因为夹具端口冲突；Linux 压力测试仍验证该平台，官方客户端对照在新失败或需要独立证据时执行，不重开已结案的 macOS 根因调查：

1. 记录环境、源码身份，构建并验证测试设施。
2. 固定版本参考程序的完整回环协议矩阵，重点补 Snell 4/5；完整执行两轮，每轮单独目录。
3. AnyTLS UDP 至少 180 次新关联，保留第一次失败；有新失败或需要独立证据时按第 5 节运行官方客户端对照。
4. 拉取已开发的 Linux 资源采样并完成本机回归后，先两分钟烟测，再独立运行 24 小时，之后独立运行 72 小时。两次合计至少 96 小时，短测和 72 小时中的中间采样不能冒充独立 24 小时完成。
5. 检查清理、回传证据并更新唯一进度文档。开始长跑之后继续承担监控责任。

本任务的业务测试流量限于回环：IPv4 `127.0.0.1`，矩阵已有的 IPv6 回环 `::1`，用户态 WireGuard/MASQUE 的地址只存在私有测试栈。下载工具、Cargo/Go 依赖及 GitHub 拉取需要正常 HTTPS。不要运行会访问公网目标或修改系统的旧 `scripts/ci/interop.sh`。

本任务不包含 Linux 路由器故障实验室、主机 TUN/路由/DNS/防火墙修改、真实订阅或账号、macOS Helper/pf、原生 NE、Wi-Fi 换网、真实休眠或 Sparkle 升级保护。那些项目仍按 [acceptance.md](acceptance.md) 验收，不得因本任务成功而标记通过。依赖仅放用户目录；缺少系统软件时先报告具体依赖与平台安装方式，不自行改云电脑网络或服务。

## 2. 拉取、固定源码和预检

先读根目录 `AGENTS.md`、`docs/development.md` 的当前状态与待办，再查 `docs/engineering.md` 第 1 节、相关架构边界与 `docs/acceptance.md` 的独立协议互通部分。后续逻辑修改遵守 L2 设计、复现、测试要求。

Muse 的 GitHub 连接须能读取本仓库；认证失败时通过平台连接授权，不索取或打印个人访问令牌。在普通用户下执行，`id -u` 为 0 时先使用独立的普通测试账号。以下块在同一个 Bash 会话执行；重连时从保存的 `$SLUICE_RUN/context.sh` 恢复变量。

```bash
set -euo pipefail
umask 077
test "$(id -u)" -ne 0
export SLUICE_LAB_ROOT="$HOME/sluice-linux-lab"
mkdir -p "$SLUICE_LAB_ROOT"
export SLUICE_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
export SLUICE_RUN="$SLUICE_LAB_ROOT/runs/$SLUICE_RUN_ID"
mkdir -p "$SLUICE_RUN"
# 每批使用新的 clone，不能覆盖旧实验或在长跑中 git pull。
git clone https://github.com/qingyanzh/Sluice.git "$SLUICE_RUN/source"
cd "$SLUICE_RUN/source"
git checkout --detach "$(git rev-parse HEAD)"
git rev-parse HEAD > "$SLUICE_RUN/source-commit.txt"
git status --porcelain=v1 > "$SLUICE_RUN/source-status-before.txt"
export CARGO_BUILD_JOBS=2
export GOMAXPROCS=2
export GOCACHE="$SLUICE_LAB_ROOT/go-cache"
export GOPATH="$SLUICE_LAB_ROOT/go-path"
declare -p SLUICE_LAB_ROOT SLUICE_RUN_ID SLUICE_RUN CARGO_BUILD_JOBS GOMAXPROCS GOCACHE GOPATH \
  > "$SLUICE_RUN/context.sh"
{
  date -u --iso-8601=seconds
  id
  uname -a
  lscpu
  free -h
  df -h "$SLUICE_LAB_ROOT"
  findmnt -T "$SLUICE_LAB_ROOT"
  cat /proc/sys/kernel/random/boot_id
  rustc -Vv
  cargo -V
  go version
  python3 --version
  openssl version
  python3 -c 'import ssl; print(ssl.OPENSSL_VERSION); assert ssl.HAS_TLSv1_3'
  ss -lntup
  ip -j address show
  ip -j route show table all
  ip -j -6 route show table all
} > "$SLUICE_RUN/preflight.txt" 2>&1
```

**源码边界**：本手册首次交接时，GitHub 代码基线为 `b752926cce7f752aa8b3adc959844d9a12469508`，手册提交本身不包含开发机优先级 1、2 及界面工作的未提交修改。以云端实际拉取 SHA、工作区补丁、内核和 soak 二进制 SHA-256 为准；不能将结果登记为未上传工作区已验证。要测试后续修复，须取得相应源码后开始新批次，不替换正在长跑的二进制。

依赖检查：Git、Rust/Cargo、C 编译器与基础构建工具、Python 3（TLS 1.3）、OpenSSL 命令及共享库、libsodium 共享库、OpenSSH 的 `sshd`/`ssh-keygen`、Go、`tmux`、GNU `timeout`、`ip`、`ss`。
Go 最低版本由 `scripts/ci/protocol-peer/go.mod` 决定，当前为 1.26.0；Rust 需能构建当前 lockfile。
版本不足时安装隔离的用户工具链，记录来源与摘要；不要改 `go.mod`、`Cargo.lock` 或参考版本以迁就环境。
4 核／7.7 GB 先用两个构建任务，OOM 时降到一个并记录失败，不能悄悄改优化设置后混用结果。

检查进程数、文件描述符上限和磁盘余量；若云平台会自动回收、冻结电脑或限制连续运行，先明确最长可用时间与恢复方式。`tmux` 只能应对终端断开，不能保证虚拟机存活或 Muse 自动回访。

## 3. 构建与参考程序

每个命令保留标准输出、标准错误和退出码。命令失败时先记录原因；不要用 `|| true` 把失败改成通过。

```bash
cd "$SLUICE_RUN/source"
cargo build --release --locked -j 2 > "$SLUICE_RUN/build.log" 2>&1
cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib \
  > "$SLUICE_RUN/test-quinn.log" 2>&1
mkdir -p "$SLUICE_RUN/bin"
cp target/release/sluice "$SLUICE_RUN/bin/sluice"
sha256sum "$SLUICE_RUN/bin/sluice" > "$SLUICE_RUN/core.sha256"
python3 -I -m unittest discover -s scripts/ci -p test_protocol_refs.py \
  > "$SLUICE_RUN/test-refs.log" 2>&1
python3 -I -m unittest discover -s scripts/ci -p test_protocol_interop.py \
  > "$SLUICE_RUN/test-fixtures.log" 2>&1
python3 -I scripts/ci/download_protocol_refs.py \
  --output "$SLUICE_RUN/references" > "$SLUICE_RUN/download-refs.log" 2>&1
(
  cd scripts/ci/protocol-peer
  go build -mod=readonly -o "$SLUICE_RUN/references/tools/protocol-peer" .
) > "$SLUICE_RUN/build-peer.log" 2>&1
mkdir -p "$SLUICE_RUN/upstream"
git clone https://github.com/shadowsocksrr/shadowsocksr.git "$SLUICE_RUN/upstream/shadowsocksr"
git -C "$SLUICE_RUN/upstream/shadowsocksr" checkout --detach b365980a82d7309f4ed368c6bd958ee080cdd37b
git -C "$SLUICE_RUN/upstream/shadowsocksr" rev-parse HEAD > "$SLUICE_RUN/ssr-commit.txt"
```

本次先执行上面的设施回归。下载脚本为 Linux/amd64 选固定版本，包含官方 Snell 4.1.1、5.0.1；检查 `reference-versions.json` 中每个条目，缺失、下载失败或校验失败都保留。无上游摘要的资产只有“官方 HTTPS 来源＋本地摘要”，不能写成已核对上游 digest。SSR 加载失败时明确定位真实 `libcrypto`／`libsodium`，通过 `--ssr-libcrypto`／`--ssr-libsodium` 传入绝对路径，不能换成其他实现后仍声称原版通过。

不要把旧 138／140 的历史数量当目标，实际数量以本次 `results.json` 为准。当前矩阵已加入 Hysteria v1 官方服务端、juicity、sing-box 服务端 H1/sing-mux；逐项读取本次实际结果。H1单独广告/接收帧上限补强保留大接收队列，plain/obfs保留4096后32字节并四路并发关联；juicity大包参考截断继续保留FAIL，不能缩包。两个独立WireGuard节点必须生成不同peer身份。Brutal实际吞吐仍未由本矩阵覆盖，最新结论见development.md。

排查重复异常时使用 `--filter '用例正则' --case-rounds 12 --udp-rounds 3`，每批新目录；控制为短验证，完整矩阵与长跑分别执行。
读取每条 `phase`、`tcp_parallel`、`udp` 与 `case_round`，不能从 `tcp=PASS` 推断四并发已过，也不能把 `udp=NOT_RUN` 当UDP失败。
TLS源站观察证据在 `tls-origin-evidence.jsonl`，case/phase是处理开始时固定标签，需结合peer/时间；TUIC错误链给出握手、认证或开流阶段。
原始失败不得被下一轮PASS覆盖，独立客户端对照也须证明没有DIRECT回退。

## 4. 两轮完整协议矩阵

```bash
cd "$SLUICE_RUN/source"
python3 -I scripts/ci/protocol_interop.py \
  --core "$SLUICE_RUN/bin/sluice" \
  --tools "$SLUICE_RUN/references/tools" \
  --ssr-source "$SLUICE_RUN/upstream/shadowsocksr" \
  --output "$SLUICE_RUN/matrix-1" > "$SLUICE_RUN/matrix-1.log" 2>&1
python3 -I scripts/ci/protocol_interop.py \
  --core "$SLUICE_RUN/bin/sluice" \
  --tools "$SLUICE_RUN/references/tools" \
  --ssr-source "$SLUICE_RUN/upstream/shadowsocksr" \
  --output "$SLUICE_RUN/matrix-2" > "$SLUICE_RUN/matrix-2.log" 2>&1
```

每轮都必须有非空的 `results.json`，检查 `PASS`、`FAIL`、`MISSING_REFERENCE` 数量及逐项名称。**进程退出 0 仍可能含 `MISSING_REFERENCE`**，过滤器零匹配也不能算通过。显式核对 Snell 4、Snell 5、Snell 5 HTTP/3 的结果；不能只检查普通 TCP 就登记全部 Snell 已验。失败的第一轮照实保存，修复或重跑使用新的目录，结论说明差异，不能删除失败只保留最后一轮。

## 5. AnyTLS UDP 重复关联与独立对照

macOS 历史超时已确认是参考端与夹具的 UDP 端口共享；修正夹具后的重复关联结果见 `dev-log.md`。Linux 运行须包含修正后的夹具，新的失败仍需区分 Sluice、参考端与夹具，不能套用旧结论自动排除。

先用本次内核单独执行：

```bash
cd "$SLUICE_RUN/source"
python3 -I scripts/ci/protocol_interop.py \
  --core "$SLUICE_RUN/bin/sluice" \
  --tools "$SLUICE_RUN/references/tools" \
  --filter '^anytls-go$' --udp-rounds 180 --core-log sluice=debug \
  --output "$SLUICE_RUN/anytls-sluice" > "$SLUICE_RUN/anytls-sluice.log" 2>&1
```

这是 180 次新 UDP 关联，每次都验证夹具原有的大小及 nonce；一次超时即失败，不自动重试为 PASS。再在不同空目录做同样参数的第二轮，保留结果。`--filter` 只过滤用例，现有夹具仍可能初始化其他参考程序；这是工具现状，不要误认为那些未选协议也受压测。

需要官方客户端对照时必须实际运行，不能用“官方也可能失败”替代，也不能把尚未执行的可选对照标为通过：

1. 将 `anytls/anytls-go` 的 `v0.0.13` 克隆到本批 `upstream/anytls-go`，记录 `git rev-parse HEAD` 和 `git status`；用它的 `go.mod`/`go.sum` 执行 `go build -mod=readonly -o "$SLUICE_RUN/bin/anytls-client" ./cmd/client`，保存构建日志和二进制 SHA-256。不要修改官方协议实现。
2. 在本批产物目录编写一个很小的 Python 启动器，导入本次源码 `scripts/ci/protocol_interop.py` 的 `Suite`，沿用原来的 TCP/UDP 负载、nonce、超时、源站和证据记录；只替换客户端。用明确的源码路径导入，不用开发机绝对路径。
3. 官方对照只调用 `setup_quic_and_anytls` 建参考并过滤 `^anytls-go$`；将其他 `setup_*`（包括 relays）变成空操作；`select` 为空操作；重写 `start_core`，从 `anytls-go` 节点定义取回环服务端端口，用 `Suite.spawn` 启动下面的命令并限时等待 SOCKS 监听就绪。**不得启动 Sluice 进程**。`Suite.run` 仍负责所属进程清理，`args.udp_rounds=180`，其余参数显式提供。

   ```text
   anytls-client -l 127.0.0.1:<本批 socks_port> -s 127.0.0.1:<参考端口> -p test-secret
   ```

4. 首先验证单次关联和 TCP 正向控制，再分别执行两轮 180 次；启动器源码、参数、结果与日志一并交回。若无法可靠复用夹具，记录“官方对照尚未执行”和阻塞点，不能伪造对照结论。

失败后保留 `udp-evidence.jsonl`、内核/官方客户端和参考服务端日志，定位“客户端发送→源站收到→源站回送→客户端收到”停在哪一步。关联序号、nonce、端口、包大小和超时必须能对应。可对专用回环端口抓包；仅在具备抓包权限时执行，不抓其他业务，也不为抓包改防火墙。测试证书、私钥、API 令牌和 TLS keylog 仅放私有原始目录，不上传 GitHub。

源站收到看 `echo_received`，完整交给OS发送看 `echo_sent`；后者不证明对端收到。`echo_failed` 或 `failure_kind=fixture` 应先排查源站/证据写入错误，保留原失败。旧批次 `echo` 记于sendto之前，只能证明收到，不能证明回送。

结论区分：Sluice 独有失败、两客户端均失败、Linux 未复现、参考/夹具无法建立正向控制。官方也失败不证明 Sluice 一定没有独立问题；Linux 未复现不抹掉 macOS 已有失败。

## 6. Linux 长跑采样适配是启动门槛

当前源码已加入 `benches/soak/resource.rs`：Linux 读取 `/proc`，macOS 保留原系统工具；读取/解析失败不会静默变零。开发机已完成解析/失败夹具和 macOS 实际进程验证，Linux 实效由 Muse 在本电脑验收，不重复改写已完成适配。

先执行以下 std-only 回归（无需链接内核），核对真实子进程的 RSS、FD、线程增量、Threads/task 一致性与失效进程错误；7 项通过，唯一 ignored 是被父测试显式启动的子进程入口，不是遗漏的业务检查：

```bash
rustc --edition=2021 --test tests/soak_sampling.rs -o "$SLUICE_RUN/bin/soak-sampling-tests"
"$SLUICE_RUN/bin/soak-sampling-tests" > "$SLUICE_RUN/soak-sampling-tests.log" 2>&1
```

失败时保留结果并排查；不得删除检查、让错误变零或放宽负载/泄漏阈值。若须修代码，先写 L2 设计并保留补丁、源码身份和日志，按交接边界回传，不自动推送。

验证后执行：

```bash
cd "$SLUICE_RUN/source"
cargo bench --bench soak --locked -j 2 --no-run --message-format=json \
  > "$SLUICE_RUN/build-soak.jsonl" 2> "$SLUICE_RUN/build-soak.log"
python3 - "$SLUICE_RUN/build-soak.jsonl" "$SLUICE_RUN/bin/soak" <<'PY'
import json, shutil, sys
from pathlib import Path
artifacts = set()
for line in Path(sys.argv[1]).read_text().splitlines():
    row = json.loads(line)
    if (row.get('reason') == 'compiler-artifact'
            and row.get('target', {}).get('name') == 'soak'
            and row.get('executable')):
        artifacts.add(row['executable'])
assert len(artifacts) == 1, artifacts
shutil.copy2(artifacts.pop(), sys.argv[2])
PY
test -x "$SLUICE_RUN/bin/soak"
sha256sum "$SLUICE_RUN/bin/soak" > "$SLUICE_RUN/soak.sha256"
"$SLUICE_RUN/bin/soak" --minutes 2 \
  > "$SLUICE_RUN/soak-smoke-summary.json" 2> "$SLUICE_RUN/soak-smoke-samples.jsonl"
```

核对每次采样的 RSS/FD/线程/任务均有效、连接数持续增加、summary 中 `failures=0` 且 `leaks=[]`。长跑程序原退出判定允许少量连接失败，因此**不能只凭退出 0 写成零失败**。任何非零失败如实调查；未达到零失败时不得写成本任务完整通过。烟测通过后固定二进制，在构建目录外运行以释放 Cargo 锁；不在长跑期间做其他压力测试或替换程序。

## 7. 独立 24／72 小时与持续跟进

把下面包装器保存为本批私有产物（例如 `$SLUICE_RUN/soak-sequence.sh`）。它逐次创建新目录，记录真实起止时间、退出码与 boot ID，并在第一阶段失败时停止；不是后台启动后无人管理的保证。

```bash
#!/usr/bin/env bash
set -euo pipefail
umask 077
run_root=$1
soak_bin=$2
for minutes in 1440 4320; do
  case_dir="$run_root/soak-$minutes"
  mkdir "$case_dir"
  date -u --iso-8601=seconds > "$case_dir/started-at.txt"
  cat /proc/sys/kernel/random/boot_id > "$case_dir/boot-id.txt"
  sha256sum "$soak_bin" > "$case_dir/binary.sha256"
  set +e
  timeout --signal=TERM --kill-after=30s "$((minutes * 60 + 600))s" \
    "$soak_bin" --minutes "$minutes" > "$case_dir/summary.json" 2> "$case_dir/samples.jsonl"
  result=$?
  set -e
  printf '%s\n' "$result" > "$case_dir/exit-code.txt"
  date -u --iso-8601=seconds > "$case_dir/finished-at.txt"
  test "$result" -eq 0
  python3 - "$case_dir/summary.json" "$minutes" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text())
assert data['minutes'] == int(sys.argv[2]), data
assert data['connections'] > 0 and data['failures'] == 0, data
assert data['leaks'] == [], data
for field in ('rss_kb', 'fds', 'threads', 'tasks'):
    assert len(data[field]) == 2 and all(value > 0 for value in data[field]), (field, data)
PY
done
```

启动与查看：

```bash
# 保存好脚本，再启动一次；同名 tmux 会话已存在时先核实，不重复启动。
tmux new-session -d -s "sluice-soak-$SLUICE_RUN_ID" \
  bash "$SLUICE_RUN/soak-sequence.sh" "$SLUICE_RUN" "$SLUICE_RUN/bin/soak"
tmux list-sessions
```

启动后先确认实际进程和首批采样。用户明确由 Muse 负责看守，全程每 15 分钟检查一次：进程身份/存活、样本新鲜度（长跑最长约 300 秒一条）、连接数递增、RSS/FD/线程/任务、CPU、可用空间及云平台存活状态。24 小时阶段结束必须读 summary、退出码、起止时间和完整样本，再确认 72 小时阶段实际开始；72 小时结束同样复核。所有时间用带时区的 ISO 8601，原始证据建议 UTC。

Muse 必须在其可用的调度/任务能力中登记下次检查和最终回访，说明谁负责及何时检查。若平台没有跨会话调度能力，启动前明确这个限制和可执行的接手方式，不能承诺自动跟进。若只是控制连接掉线，重连后先核实同一 boot ID、PID/启动时间、二进制摘要和样本仍连续；原进程存活就继续观察，不重复启动。若云电脑重启/回收、进程退出或采样停止，保留现场、报告原因并在条件恢复后新建批次续跑该未完成阶段；发生中断的批次不计完整连续通过，不拼接时长。24h 已独立通过后才进入 72h；不能由开发机代跑或以两分钟烟测替代。

若需中止，核对本批 PID、启动时间和二进制路径后只停止所属进程；不要 `pkill sluice`、杀其他会话或删除旧证据。长跑成功也不替代 macOS 长跑或真实网络系统验收。

## 8. 清理、回传与完成判定

完成每个协议批次后确认所属子进程退出、回环监听已释放；将接口/路由/监听与预检比较。FD、内存与任务增长趋势结合原始样本复核，不能只看头尾一次。保留私有原始目录，另建经过审查的回传目录。

交回以下证据，不新建按日期划分的进度报告：

| 内容 | 必须包含 |
| --- | --- |
| 环境与身份 | 预检、源码 SHA、未提交补丁、工具链版本、内核/soak/参考 SHA-256、参考来源与验证级别 |
| 协议矩阵 | 两轮 results、准确的 PASS/FAIL/MISSING_REFERENCE 数量和名称、Snell 4/5 及 HTTP/3 单独结论、失败日志 |
| AnyTLS | 两客户端各轮关联数、首次失败序号、正向控制、启动器源码、逐包证据；明确是否实际启动过 Sluice |
| 长跑 | 两分钟烟测、独立 24h 和 72h 的起止/boot ID/退出码/summary/完整样本、检查记录、任何中断与恢复 |
| 清理与边界 | 所属进程/监听退出证据、前后接口路由对照、未执行项及具体阻塞 |

本地原始矩阵目录含测试私钥、API 令牌和生成配置，**不得整目录提交或作为公开附件上传**。只拷贝并逐项审查白名单文件（results、脱敏日志、采样、摘要、公开源码补丁和版本清单）；日志也要检查令牌、账号与路径隐私。把简要状态与证据位置补进 `docs/development.md` 的“当前状态”“规划”和最新“开发记录”；补丁及脱敏产物交回用户，不自动推送代码、打包或部署。

只有实际完成的步骤才标通过。尚在运行写“运行中＋已运行时长＋下次检查”，缺参考写“缺参考”，不能运行写“阻塞＋原因”。完整矩阵通过、AnyTLS 稳定性通过、24h 通过、72h 通过是四个独立结论。
