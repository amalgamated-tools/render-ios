import Foundation

/// An Int a stub transport's route closure can bump and read, to answer a sequence of requests
/// differently.
final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }

    /// Adds one and returns the value from before.
    func next() -> Int {
        lock.withLock {
            defer { _value += 1 }
            return _value
        }
    }
}
