# Sluice patch to quinn-udp 0.5.16

Upstream: <https://github.com/quinn-rs/quinn>, subdirectory `quinn-udp`; copied from the crates.io
release with its manifests, lockfile, tests and MIT/Apache licenses.

Changes in `src/unix.rs`, marked `SLUICE`:

- `recv` returns `NotConnected` when `recvmsg` (or `recvmsg_x`) reads 0 bytes and no sender: the
  socket was shut for receiving and will read so for ever.
- `decode_recv` returns an empty datagram when the kernel wrote no sender. Upstream read the
  uninitialized name and then hit `unreachable!()`.

Why: a socket that was shut reads like this; on macOS the system can do that to a socket in use
(who did in the field is not recorded). The panic poisoned the
QUIC endpoint's lock, the endpoint panicked again while it was dropped, and the whole core ended
(a user's Mac, 12-15 and 12-20: every connection cut, and the tunnel's DNS and routes left for
netops to remove). With the error the endpoint ends alone; its connections close and are dialled
again. An empty datagram is not an error and was never one: it has a sender.

Test: `recv_single_reports_a_socket_that_was_shut` panics at upstream's line 792, as the two crash
reports do.

```sh
cargo test --manifest-path vendor/quinn-udp/Cargo.toml --locked --lib recv_single_reports
```

Upstream's `recv_single_skips_truncated_datagrams` is not part of the check: it reads before the
datagram it just sent has arrived, and failed 99 of 100 runs on macOS 27 without this patch.
