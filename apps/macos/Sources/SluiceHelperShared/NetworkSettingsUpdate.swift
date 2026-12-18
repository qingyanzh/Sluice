/// Tracks acknowledged settings, independently of the platform's asynchronous apply call.
/// The owner serializes access and retries failed requests on its maintenance timer.
public struct NetworkSettingsUpdate<Value: Equatable> {
    public struct Request: Equatable {
        fileprivate let sequence: UInt64
        public let value: Value
    }
    public private(set) var applied: Value?
    private var pending: Request?
    private var sequence: UInt64 = 0

    public init() {}

    public mutating func begin(_ value: Value) -> Request? {
        guard pending == nil, applied != value else { return nil }
        sequence &+= 1
        let request = Request(sequence: sequence, value: value)
        pending = request
        return request
    }

    @discardableResult
    public mutating func complete(_ request: Request, succeeded: Bool) -> Bool {
        guard pending == request else { return false }
        pending = nil
        if succeeded { applied = request.value }
        return true
    }

    public mutating func reset() {
        sequence &+= 1
        pending = nil
        applied = nil
    }
}

extension NetworkSettingsUpdate: Sendable where Value: Sendable {}
extension NetworkSettingsUpdate.Request: Sendable where Value: Sendable {}
