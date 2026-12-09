import Testing

@testable import LockIMEKit

/// A controllable lookup: counts calls, and holds every call until `release()`
/// so a test can line up concurrent callers while one is still in flight.
private actor LookupProbe {
    private(set) var calls = 0
    private var released = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func lookup(_ key: String) async -> String {
        calls += 1
        let call = calls
        if !released {
            await withCheckedContinuation { held.append($0) }
        }
        return "\(key)#\(call)"
    }

    func release() {
        released = true
        held.forEach { $0.resume() }
        held.removeAll()
    }

    /// Re-arm the gate for a following round.
    func hold() { released = false }
}

@MainActor
@Suite("SharedLookup")
struct SharedLookupTests {
    /// Spin the main actor until `condition` holds, so a test can wait for the
    /// in-flight lookup to register (the callers above are unstructured tasks).
    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 1000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("condition never became true")
    }

    @Test("concurrent callers for one key share a single lookup")
    func sharesInFlightLookup() async {
        let probe = LookupProbe()
        let lookups = SharedLookup<String, String>()

        let first = Task { await lookups.value(for: "a") { await probe.lookup("a") } }
        await waitUntil { await probe.calls == 1 }
        let second = Task { await lookups.value(for: "a") { await probe.lookup("a") } }
        await waitUntil { lookups.callerCount("a") == 2 }
        await probe.release()

        #expect(await first.value == "a#1")
        #expect(await second.value == "a#1")
        #expect(await probe.calls == 1)
    }

    @Test("cancelling one caller leaves the shared lookup to the others")
    func cancellingOneCallerKeepsLookup() async {
        let probe = LookupProbe()
        let lookups = SharedLookup<String, String>()

        let cancelled = Task { await lookups.value(for: "a") { await probe.lookup("a") } }
        await waitUntil { await probe.calls == 1 }
        let survivor = Task { await lookups.value(for: "a") { await probe.lookup("a") } }
        await waitUntil { lookups.callerCount("a") == 2 }
        cancelled.cancel()
        await probe.release()

        #expect(await survivor.value == "a#1")
        #expect(await probe.calls == 1)
    }

    @Test("a completed lookup is not reused: the next call looks up afresh")
    func completionAllowsRefresh() async {
        let probe = LookupProbe()
        let lookups = SharedLookup<String, String>()
        await probe.release()

        #expect(await lookups.value(for: "a") { await probe.lookup("a") } == "a#1")
        #expect(lookups.isPending("a") == false)
        #expect(lookups.callerCount("a") == 0)
        #expect(await lookups.value(for: "a") { await probe.lookup("a") } == "a#2")
        #expect(await probe.calls == 2)
    }

    @Test("different keys never share a lookup")
    func keysAreIndependent() async {
        let probe = LookupProbe()
        let lookups = SharedLookup<String, String>()

        let a = Task { await lookups.value(for: "a") { await probe.lookup("a") } }
        await waitUntil { await probe.calls == 1 }
        let b = Task { await lookups.value(for: "b") { await probe.lookup("b") } }
        await waitUntil { await probe.calls == 2 }
        #expect(lookups.isPending("a"))
        #expect(lookups.isPending("b"))
        await probe.release()

        #expect(await a.value == "a#1")
        #expect(await b.value == "b#2")
    }
}

@Suite("BlockingWorkQueue")
struct BlockingWorkQueueTests {
    @Test("runs work off the calling task and returns its result")
    func returnsResult() async {
        let queue = BlockingWorkQueue(name: "test", width: 2)
        let results = await withTaskGroup(of: Int.self) { group in
            for i in 0 ..< 8 {
                group.addTask { await queue.run { i * i } }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.sorted() == (0 ..< 8).map { $0 * $0 })
    }
}
