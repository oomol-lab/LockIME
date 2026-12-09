import Foundation

/// A small, bounded pool of dedicated threads for blocking I/O that async code
/// must await (LaunchServices queries, bundle and icon reads).
///
/// Swift's cooperative pool has only one thread per core and expects work that
/// never blocks. Running a lookup that can stall indefinitely there (a hung
/// volume, a busy system service) can starve every other async task in the
/// process (issue #75). Work submitted here blocks one of this queue's own
/// threads instead, at most `width` at a time.
public final class BlockingWorkQueue: Sendable {
    private let queue: OperationQueue

    public init(name: String, width: Int) {
        let queue = OperationQueue()
        queue.name = name
        queue.maxConcurrentOperationCount = width
        queue.qualityOfService = .userInitiated
        self.queue = queue
    }

    /// Run `work` on this queue and resume with its result.
    public func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: work()) }
        }
    }
}
