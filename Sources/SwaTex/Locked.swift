import Foundation

/// A value behind a lock, with the `withLock` shape this package uses.
///
/// Stands in for `Synchronization.Mutex`, which needs watchOS 11 / tvOS 18 and later: the package builds for
/// watchOS 10 and tvOS 17 with this instead. It is a plain `NSLock`, so unlike `Mutex` it does not donate the
/// quality of service of a blocked caller to the lock holder.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
