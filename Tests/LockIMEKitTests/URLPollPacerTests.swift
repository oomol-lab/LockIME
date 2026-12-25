import Foundation
import Testing

@testable import LockIMEKit

@Suite("URLPollPacer")
struct URLPollPacerTests {
    private func pacer(readAt start: TimeInterval, cost: TimeInterval = 0.001) -> URLPollPacer {
        var pacer = URLPollPacer()
        pacer.didRead(start: start, end: start + cost)
        return pacer
    }

    @Test("reads when nothing has been read yet")
    func firstRead() {
        #expect(URLPollPacer().shouldRead(now: 0))
    }

    @Test("an ordinary read never delays the next tick")
    func cheapRead() {
        #expect(pacer(readAt: 100, cost: 0.13).shouldRead(now: 101.5))
    }

    @Test("an expensive read waits in proportion to its cost, up to the cap")
    func expensiveRead() {
        let slow = pacer(readAt: 100, cost: 0.3) // ends at 100.3 → next at 103.3
        #expect(!slow.shouldRead(now: 103.2))
        #expect(slow.shouldRead(now: 103.4))

        let stalled = pacer(readAt: 100, cost: 6) // 60 s uncapped
        #expect(!stalled.shouldRead(now: 110.4))
        #expect(stalled.shouldRead(now: 110.6))
    }
}

@MainActor
@Suite("LockEngine URL polling")
struct LockEngineURLPollingTests {
    private let us: InputSourceID = "com.apple.keylayout.US"
    private let abc: InputSourceID = "com.apple.keylayout.ABC"

    @MainActor
    private final class Clock {
        var now: TimeInterval = 1000
    }

    private func makeEngine(
        url: String?
    ) -> (LockEngine, MockInputSourceProvider, MockBrowserURLProvider, MockFrontmostMonitor, Clock) {
        let provider = MockInputSourceProvider(current: us, sources: [.stub(us.rawValue), .stub(abc.rawValue)])
        let monitor = MockFrontmostMonitor(bundleID: "com.apple.Safari")
        let urls = MockBrowserURLProvider(url: url)
        let clock = Clock()
        let engine = LockEngine(
            provider: provider,
            appMonitor: monitor,
            floatingAppMonitor: MockFloatingMonitor(),
            addressBarMonitor: MockAddressBarMonitor(),
            urlProvider: urls,
            uptime: { clock.now },
            isSecureInputEnabled: { false }
        )
        engine.start()
        engine.apply(LockConfiguration(
            isEnabled: true,
            defaultSourceID: us,
            enhancedModeEnabled: true,
            urlRules: [URLRule(hostPattern: "github.com", lockedSourceID: abc)]
        ))
        return (engine, provider, urls, monitor, clock)
    }

    private func tick(_ engine: LockEngine, _ clock: Clock, count: Int = 1) {
        for _ in 0..<count {
            clock.now += 1.5
            engine.pollURL()
        }
    }

    @Test("an in-page navigation is picked up by the next tick")
    func navigation() {
        let (engine, provider, urls, _, clock) = makeEngine(url: "https://example.com")
        #expect(provider.current == us)
        urls.url = "https://github.com"
        tick(engine, clock)
        #expect(provider.current == abc)
    }

    @Test("reads that find no URL quickly are retried on every tick")
    func emptyReadsRetry() {
        // Gecko builds its accessibility tree after the first (empty) read.
        let (engine, provider, urls, _, clock) = makeEngine(url: nil)
        let initial = urls.readCount
        tick(engine, clock, count: 3)
        #expect(urls.readCount == initial + 3)
        urls.url = "https://github.com"
        tick(engine, clock)
        #expect(provider.current == abc)
    }

    @Test("expensive reads are spaced out, but an app switch still reads at once")
    func expensiveReadsSpacedOut() {
        let (engine, _, urls, monitor, clock) = makeEngine(url: nil)
        urls.onRead = { clock.now += 0.4 }
        monitor.activate("com.apple.Safari") // measures the cost: next read ≥ 4 s later
        let measured = urls.readCount
        tick(engine, clock, count: 2)
        #expect(urls.readCount == measured)
        tick(engine, clock)
        #expect(urls.readCount == measured + 1)

        monitor.activate("com.apple.Safari")
        #expect(urls.readCount == measured + 2)
    }
}
