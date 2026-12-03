# Sluice patch to quinn-proto 0.11.19

Upstream: <https://github.com/quinn-rs/quinn>, commit
`8192ed399a26a6e8f0aba43d10ec8badaa5b905e`, subdirectory `quinn-proto`.
The crates.io archive SHA-256 is
`0e750cca55fe4f0439a15d0bb529da9651e79993e8e72c61a899a36d462befbe`.
The upstream Cargo manifests, lockfile and MIT/Apache licenses are preserved.

## Independent DATAGRAM advertisement and queue capacity

Old quic-go in Hysteria v1.3.5 checks the peer's advertised DATAGRAM frame limit
before queueing, but can accept a frame that cannot fit its path MTU. The frame
then blocks the send queue rather than triggering Hysteria's fragmentation.
Quinn previously derived its advertisement from receive queue capacity. Reducing
that queue to force fragmentation would discard bursts of fragments.

`TransportConfig::datagram_receive_frame_size` adds an optional advertisement
limit. The advertised value is the minimum of this limit, receive queue size,
and the existing 65535 cap. The default `None` preserves upstream behavior;
disabling the receive queue still disables DATAGRAM. Receive queue capacity,
metadata accounting and eviction are unchanged. When the independent limit is
configured, the receiver enforces the same effective limit and closes a violating
peer with PROTOCOL_VIOLATION (RFC 9221 section 3). The frame iterator records actual
wire bytes, including type and optional length, so valid boundary frames and
non-minimal length encodings are handled correctly. Default configurations retain
upstream receive behavior.

Only Sluice's Hysteria v1 transport sets this limit, to 1100 bytes, leaving
header room within a minimum-sized QUIC packet. Other QUIC transports retain
their original settings. Neither upstream reference code nor protocol payload
sizes are changed.

Modified upstream files: `src/config/transport.rs`, `src/transport_parameters.rs`,
`src/frame.rs`, `src/connection/mod.rs`, `src/connection/datagrams.rs` (test-only
injection helper), and `src/tests/mod.rs`. The extra tests verify a negotiated small limit with a
large queue, eight queued messages followed by a small one, oversized-send
rejection, a smaller queue, and disabled DATAGRAM. Raw-frame tests cover both LEN
forms, non-minimal lengths, and exact/over-limit boundaries. An encrypted-peer
test bypasses the sender API to verify that the receiver accepts exactly 1100
wire bytes and closes on 1101 without delivering the offending packet.

Run the upstream and added tests with the preserved standalone lockfile:

```sh
cargo test --manifest-path vendor/quinn-proto/Cargo.toml --locked --lib
```

CI runs this command separately because the dependency is not a workspace member.
Independent protocol checks retain 4096-byte packets, then send a small packet
on the same association, with four simultaneous associations for official H1
plain and obfs servers. Full results and environment limitations belong to
`docs/development.md` and `docs/test-matrix.md`.
