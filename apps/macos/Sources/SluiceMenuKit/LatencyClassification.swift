/// The control API uses nil for untested nodes and negative values for failed checks.
public enum LatencyClassification: Equatable {
    case untested, good, ok, slow, timeout

    public init(milliseconds: Int?) {
        switch milliseconds {
        case nil: self = .untested
        case .some(..<0): self = .timeout
        case .some(0..<300): self = .good
        case .some(300..<500): self = .ok
        default: self = .slow
        }
    }
}
