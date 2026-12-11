import Foundation
import Observation

/// Calls `changed` with what `read` returns now, and again each time an
/// observable property it reads changes it: the way to follow `@Observable`
/// settings outside a view. Stops when cancelled or released.
@MainActor
final class Watch<Value: Equatable> {
    private let read: @MainActor () -> Value
    private let changed: @MainActor (Value) -> Void
    private var last: Value
    private var active = true

    init(_ read: @escaping @MainActor () -> Value, changed: @escaping @MainActor (Value) -> Void) {
        self.read = read
        self.changed = changed
        last = read()
        changed(last)
        _ = track()
    }

    func cancel() {
        active = false
    }

    /// Reads the value and arms for its next change.
    private func track() -> Value {
        withObservationTracking { read() } onChange: { [weak self] in
            // Told before the change lands: read the new value on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.fire() }
            }
        }
    }

    private func fire() {
        guard active else { return }
        let value = track()
        guard value != last else { return }
        last = value
        changed(value)
    }
}
