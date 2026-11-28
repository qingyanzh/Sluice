Source: narrowlink/ipstack 1.0.1, copied from the crates.io release with its Apache-2.0 license.

Local changes (all in `src/stream/tcp.rs`, marked `SLUICE`):

- The SYN-ACK waits for `IpStackTcpStream::accept()` or the first read or write. A proxy can
  reach the destination first; a stream dropped before that answers the SYN with RST|ACK, so
  the client's `connect` fails at once (as against a closed port) instead of the handshake
  succeeding toward a destination nobody can reach.
- A stream dropped while the session is open (SYN-RECEIVED, ESTABLISHED, CLOSE-WAIT) sends
  RST|ACK. Upstream ipstack only stopped its task, so the client kept a connection nobody
  served and waited until its own timeout.
- A SYN repeated while the handshake waited (or after a lost SYN-ACK) is answered again.

Why: in enhanced mode every destination the tunnel could not reach (no route, a node down, a
refused dial) looked reachable to apps and then hung. WeChat's IPv6 image servers on a network
without routable IPv6 were one case: the app never fell back to IPv4.
