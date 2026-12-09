import Foundation

/// Coalesces concurrent async lookups by key: while a lookup for a key is in
/// flight, every further caller for that key awaits the same result instead
/// of starting its own (issue #75). Once it completes, the next call starts a
/// fresh lookup, so nothing is cached here.
///
/// The lookup runs in its own unstructured task, so cancelling a caller (a row
/// scrolled away, a dismissed sheet) never cancels the work other callers, or
/// a later caller, are still awaiting.
@MainActor
public final class SharedLookup<Key: Hashable & Sendable, Value: Sendable> {
    private var inFlight: [Key: Task<Value, Never>] = [:]

    public init() {}

    /// Whether a lookup for `key` is currently in flight.
    public func isPending(_ key: Key) -> Bool {
        inFlight[key] != nil
    }

    /// The result of `perform` for `key`, shared with any lookup for `key`
    /// already in flight.
    public func value(
        for key: Key,
        perform: @escaping @Sendable () async -> Value
    ) async -> Value {
        if let pending = inFlight[key] { return await pending.value }
        let lookup = Task { @MainActor [weak self] in
            let value = await perform()
            self?.inFlight[key] = nil
            return value
        }
        inFlight[key] = lookup
        return await lookup.value
    }
}
