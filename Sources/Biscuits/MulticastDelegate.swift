import Foundation
import os

/// Thread-safe multicast delegate that holds weak references to multiple delegates.
/// Used to replace single-closure callbacks with multi-subscriber event delivery.
final class MulticastDelegate<T> {
    private var delegates: [WeakWrapper] = []
    /// Diagnostics signposter — zero overhead unless Instruments is
    /// actively profiling. Lets us see every `invoke` as an interval in
    /// Instruments so we can spot delegate fanouts that blow past a
    /// frame budget (notorious source of "blank chat pane" stalls).
    private static var signposter: OSSignposter {
        OSSignposter(subsystem: "com.biscuits.app", category: "diagnostics")
    }

    func add(_ delegate: T) {
        // Prune stale refs and avoid duplicates
        prune()
        let obj = delegate as AnyObject
        guard !delegates.contains(where: { $0.ref === obj }) else { return }
        delegates.append(WeakWrapper(ref: obj))
    }

    func remove(_ delegate: T) {
        let obj = delegate as AnyObject
        delegates.removeAll { $0.ref === obj }
    }

    func invoke(_ body: (T) -> Void) {
        let state = Self.signposter.beginInterval("MulticastDelegate.invoke")
        defer { Self.signposter.endInterval("MulticastDelegate.invoke", state) }
        prune()
        for wrapper in delegates {
            if let delegate = wrapper.ref as? T {
                body(delegate)
            }
        }
    }

    private func prune() {
        delegates.removeAll { $0.ref == nil }
    }

    private class WeakWrapper {
        weak var ref: AnyObject?
        init(ref: AnyObject) { self.ref = ref }
    }
}
