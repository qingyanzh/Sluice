import Foundation
import Observation

/// Watches `@Observable` state from outside a view: `changed` runs on the main queue after
/// any property that `read` touched has changed, then watches again with what `read` touches
/// that time. Changes that land before `changed` runs are delivered together, once.
/// Stops when cancelled or released.
@MainActor
final class ObservationWatch {
    private let read: @MainActor () -> Void
    private let changed: @MainActor () -> Void
    private var cancelled = false

    /// `initial` also runs `changed` once now, like a Combine sink on a `@Published` value.
    init(initial: Bool = false, read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        self.read = read
        self.changed = changed
        arm()
        if initial { changed() }
    }

    /// Watches the value `value` returns and passes each new one to `changed` (equal values are
    /// not delivered twice).
    static func value<Value: Equatable>(initial: Bool = false, _ value: @escaping @MainActor () -> Value,
                                        changed: @escaping @MainActor (Value) -> Void) -> ObservationWatch {
        var last = value()
        return ObservationWatch(initial: false, read: { _ = value() }) {
            let now = value()
            guard now != last else { return }
            last = now
            changed(now)
        }.starting(initial ? { changed(last) } : nil)
    }

    private func starting(_ first: (() -> Void)?) -> ObservationWatch { first?(); return self }

    func cancel() { cancelled = true }

    private func arm() {
        guard !cancelled else { return }
        withObservationTracking { read() } onChange: { [weak self] in
            // `onChange` runs before the new value is stored, on the mutating thread.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fire() } }
        }
    }

    private func fire() {
        guard !cancelled else { return }
        arm()
        changed()
    }

}
