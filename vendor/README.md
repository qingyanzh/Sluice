# 打过补丁的依赖

根目录 `Cargo.toml` 的 `[patch.crates-io]` 把下面五个 crate 换成这里的副本。每个副本的改动理由在它自己的 `SLUICE-PATCH.md`，改动本身以补丁形式放在 `patches/`，由 `scripts/vendor_patches.py` 从 crates.io 的发布包生成和核对。

| crate | 副本版本 | 改动 | 上游 |
| --- | --- | --- | --- |
| `h3` | 0.0.8 | RFC 9484 `connect-ip`、按对端设置发 DATAGRAM、普通 CONNECT 不带 `:scheme`/`:path` | hyperium/h3 |
| `h3-quinn` | 0.0.10 | `poll_finish` 等对端确认全部数据后才完成 | hyperium/h3 |
| `ipstack` | 1.0.1 | SYN-ACK 等代理连上目标再回；放弃的连接回 RST；ICMP 不可达 | narrowlink/ipstack |
| `quinn-proto` | 0.11.19 | 可单独限制通告的 DATAGRAM 帧大小（Hysteria v1） | quinn-rs/quinn |
| `quinn-udp` | 0.5.16 | 系统关掉套接字时返回错误，不再 panic 使内核退出 | quinn-rs/quinn |

## 为什么要核对

副本不会自动收到上游的修复，`cargo deny` 也不检查路径依赖的安全公告；对 `vendor/` 的改动又容易在审阅里漏掉。所以：

- `python3 -I scripts/vendor_patches.py`：重新下载副本所在版本的发布包，逐文件比较，补丁与副本不一致就失败（Gate 工作流的 Linux 任务每次都跑；需要联网，本机虚拟机离线 CI 不跑）。
- 改了副本：先确认 `SLUICE-PATCH.md` 写了原因，再运行 `--write` 重新生成补丁，和代码一起提交。
- `--latest`：列出上游更新的版本。升级时先在新版本上 `git apply` 补丁，冲突的部分按 `SLUICE-PATCH.md` 的原因重做，跑 `cargo test`、`cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib` 和 `tun::tests`。

## 交给上游

补丁的路径以 crate 根目录为准（`a/src/...`）。在上游仓库里用 `git apply --directory=<crate 在该仓库里的目录>`（例如 h3 仓库里的 `h3` 或 `h3-quinn`），再按上游的贡献说明提交。是否以及何时提交由维护者决定；上游接受并发版后，删掉对应的 `[patch.crates-io]` 条目和这里的副本。
