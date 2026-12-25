import Foundation

/// Decides when an enhanced-mode poll tick may read the browser's URL.
///
/// The read is a synchronous Accessibility walk of the browser's window. It
/// costs about a millisecond when the URL sits near the root, but hundreds of
/// milliseconds (on our main thread *and* in the browser) when the window
/// exposes no URL and the walk runs out its whole node budget. After an
/// expensive read the pacer therefore waits `costMultiplier` times as long as it
/// took, bounding the share of time spent reading. A read under 150 ms never
/// delays the next tick; that includes the quick, empty read of a browser that
/// is still building its accessibility tree, which must be retried right away.
struct URLPollPacer {
    static let interval: TimeInterval = 1.5
    /// Lets the system coalesce our wakeup with others.
    static let tolerance: TimeInterval = 0.15
    static let costMultiplier: Double = 10
    /// Cap on the wait, so one read stalled by an unresponsive browser cannot
    /// suspend URL rules for long.
    static let maxBackoff: TimeInterval = 4.5

    /// Uptime before which ticks skip the read, or 0 for no backoff.
    private var resumesAt: TimeInterval = 0

    /// Record a read, whatever triggered it (a tick, an app switch, a config edit).
    mutating func didRead(start: TimeInterval, end: TimeInterval) {
        let backoff = (end - start) * Self.costMultiplier
        // Ticks are already `interval` apart, so a shorter wait could only delay
        // the pending one (a read triggered by an event falls between ticks).
        resumesAt = backoff > Self.interval ? end + min(backoff, Self.maxBackoff) : 0
    }

    /// How long a tick at uptime `now` must still wait before it may read.
    func backoffRemaining(at now: TimeInterval) -> TimeInterval { max(0, resumesAt - now) }
}
