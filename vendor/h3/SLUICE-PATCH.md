Source: hyperium/h3 0.0.8, copied from the crates.io release with its MIT license.

Local changes:

- Expose and parse the RFC 9484 `connect-ip` extended CONNECT protocol.
- Expose the negotiated peer HTTP Datagram setting so QUIC DATAGRAM frames are
  sent only when the peer has advertised RFC 9297 support.
- Omit `:scheme` and `:path` for ordinary RFC 9114 CONNECT requests, while
  preserving them for extended CONNECT. TrustTunnel uses ordinary CONNECT.

Protocol references: https://www.rfc-editor.org/rfc/rfc9484.html and
https://www.rfc-editor.org/rfc/rfc9114.html#section-4.4 .
