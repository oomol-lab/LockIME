import Foundation

/// Decides whether an enhanced-mode poll tick may read the browser's URL.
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
    static let interval: Duration = .milliseconds(1500)
    /// Lets the system coalesce our wakeup with others.
    static let tolerance: Duration = .milliseconds(150)
    static let costMultiplier: Double = 10
    /// Cap on the wait, so one read stalled by an unresponsive browser cannot
    /// suspend URL rules for long. Three ticks, i.e. just under 5 s.
    static let maxBackoff: TimeInterval = 4.5

    /// Uptime before which ticks skip the read.
    private var resumesAt: TimeInterval = 0

    /// Record a read, whatever triggered it (a tick, an app switch, a config edit).
    mutating func didRead(start: TimeInterval, end: TimeInterval) {
        resumesAt = end + min((end - start) * Self.costMultiplier, Self.maxBackoff)
    }

    /// Whether a tick at uptime `now` may read.
    func shouldRead(now: TimeInterval) -> Bool { now >= resumesAt }
}
