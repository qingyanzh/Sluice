/// The values a latency carries through the app: nil before any test, `failed` for a test that
/// did not pass, `noRoundTrip` for one that passed without a round trip (the test site would not
/// keep the connection; the core says why), otherwise the round trip in milliseconds.
public enum LatencyValue {
    public static let failed = -1
    public static let noRoundTrip = -2
}

/// The one judgement of a latency, which is the round trip of a second request on a connection
/// the test already opened (the core's `rtt_ms`, 2026-12-11).
///
/// Bands, 2026-12-11: under 100 ms good, under 200 ms ok, slower is slow. Before, the reading
/// was the first response (DNS, TCP, the proxy's handshake, the test site's TLS and one
/// request), banded 300/500. That figure is about three end-to-end round trips (the site's TLS
/// 1.3 handshake, the request, and the node reaching the site), so 300/500 corresponds to about
/// 100/170 ms of round trip; 100/200 is that, rounded to the usual bands for a round trip
/// (ping). Real nodes could not be measured for this: the test VM has no outside network and
/// this Mac's network is off limits (`docs/acceptance.md` 1.1, 2). The core's real-connection
/// quality (`stats::quality`) bands first responses and keeps 300/500.
public enum LatencyClassification: Equatable {
    case untested, good, ok, slow, timeout
    /// Passed, but no round trip to judge.
    case noRoundTrip

    public init(milliseconds: Int?) {
        switch milliseconds {
        case nil: self = .untested
        case .some(LatencyValue.noRoundTrip): self = .noRoundTrip
        case .some(..<0): self = .timeout
        case .some(0..<100): self = .good
        case .some(100..<200): self = .ok
        default: self = .slow
        }
    }

    /// The test passed (whatever its speed, or without a round trip).
    public var passed: Bool { self != .untested && self != .timeout }
}
