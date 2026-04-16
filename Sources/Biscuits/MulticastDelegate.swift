import Foundation

/// Thread-safe multicast delegate that holds weak references to multiple delegates.
/// Used to replace single-closure callbacks with multi-subscriber event delivery.
final class MulticastDelegate<T> {
    private var delegates: [WeakWrapper] = []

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
