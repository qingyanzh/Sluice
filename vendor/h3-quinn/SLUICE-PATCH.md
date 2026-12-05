# Sluice patch to h3-quinn 0.0.10

Source: hyperium/h3 h3-quinn 0.0.10, copied from the crates.io release with its MIT license.

Local changes:

- `SendStream::poll_finish` (and so `BidiStream`'s) sends the FIN once, then completes
  only when quinn's `SendStream::stopped()` resolves: the peer acknowledged all stream data
  or stopped the stream. Upstream completes as soon as the FIN is queued, so a caller that
  closes the QUIC connection after `finish().await` (Sluice's `h3_tunnel` when both
  directions end) could discard the unacknowledged tail of an upload.

The local license is `LICENSE`. The preserved upstream README assumes the original h3 workspace (for example `../LICENSE`); those upstream-relative links are not Sluice repository paths.
