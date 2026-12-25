import Foundation
import Testing

@testable import LockIMEKit

@MainActor
@Suite("LockController")
struct LockControllerTests {
    private let us: InputSourceID = "com.apple.keylayout.US"
    private let abc: InputSourceID = "com.apple.keylayout.ABC"
    private let pinyin: InputSourceID = "com.apple.inputmethod.SCIM.ITABC"

    private func make(
        current: InputSourceID,
        enabled: Bool = false,
        revertsInSecureInput: Bool = false,
        secureInput: FakeSecureInput = FakeSecureInput(),
        idle: FakeUptime = FakeUptime(value: 0),
        scheduler: FakeScheduler = FakeScheduler()
    ) -> (LockController, MockInputSourceProvider, FakeUptime) {
        let provider = MockInputSourceProvider(
            current: current,
            sources: [.stub(us.rawValue), .stub(abc.rawValue), .stub(pinyin.rawValue, cjkv: true)]
        )
        let uptime = FakeUptime()
        let controller = LockController(
            provider: provider,
            isEnabled: enabled,
            revertsInSecureInput: revertsInSecureInput,
            uptime: uptime.read,
            isSecureInputEnabled: secureInput.read,
            idleTime: idle.read,
            scheduler: scheduler.schedule
        )
        return (controller, provider, uptime)
    }

    @Test("commandSwitch with no active lock takes effect and sticks")
    func commandSwitchNoLock() {
        let (controller, provider, _) = make(current: us) // disabled (no lock)
        controller.commandSwitch(abc)
        #expect(provider.current == abc)
        #expect(controller.activationCount == 1)
        controller.selectedSourceDidChange() // nothing reverts while disabled
        #expect(provider.current == abc)
    }

    @Test("commandSwitch is a no-op when already on the source")
    func commandSwitchAlreadyThere() {
        let (controller, provider, _) = make(current: abc)
        controller.commandSwitch(abc)
        #expect(provider.selectCalls.isEmpty)
        #expect(controller.activationCount == 0)
    }

    @Test("commandSwitch yields to an active lock even inside the suppression window")
    func commandSwitchYieldsToActiveLock() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(abc)          // lock to abc: forces us→abc, opens the 0.30s settle window
        #expect(provider.current == abc)
        uptime.advance(by: 0.10)           // still inside the window
        controller.commandSwitch(pinyin)   // transient API switch
        #expect(provider.current == pinyin) // it took effect…
        controller.selectedSourceDidChange() // …and the system posts the change
        #expect(provider.current == abc)   // the lock reverted it (cleared settle window)
        #expect(controller.target == abc)  // lock target untouched
    }

    @Test("a failed commandSwitch select changes nothing and is not counted")
    func commandSwitchFailedSelectNotCounted() {
        let (controller, provider, _) = make(current: us) // disabled (no lock)
        provider.selectSucceeds[abc] = false
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.commandSwitch(abc)
        #expect(provider.selectCalls == [abc]) // attempted once…
        #expect(provider.current == us)        // …but it did not take
        #expect(controller.activationCount == 0)
        #expect(events.isEmpty)                // no event on a failed switch
    }

    @Test("commandSwitch emits one .apiCommand event with from-source and no rule context")
    func commandSwitchEmitsApiCommandEvent() {
        let (controller, _, _) = make(current: us) // disabled (no lock)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.commandSwitch(abc)
        #expect(events.count == 1)
        #expect(events.first?.reason == .apiCommand)
        #expect(events.first?.inputSource == abc)
        #expect(events.first?.fromSourceName == us.rawValue) // stub name == id
        // A command switch belongs to no rule, so it carries no app/rule context.
        #expect(events.first?.triggeringBundleID == nil)
        #expect(events.first?.ruleSource == nil)
        #expect(events.first?.matchedHost == nil)
        #expect((events.first?.durationMs ?? -1) >= 0)
    }

    @Test("disabled controller never forces a switch")
    func disabledDoesNothing() {
        let (controller, provider, _) = make(current: abc)
        controller.setTarget(us)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.isEmpty)
        #expect(controller.activationCount == 0)
    }

    @Test("enabled with no target does nothing")
    func noTargetDoesNothing() {
        let (controller, provider, _) = make(current: abc, enabled: true)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.isEmpty)
    }

    @Test("setTarget forces immediately when current differs")
    func setTargetForcesWhenMismatched() {
        let (controller, provider, _) = make(current: abc, enabled: true)
        controller.setTarget(us)
        #expect(provider.selectCalls == [us])
        #expect(provider.current == us)
        #expect(controller.activationCount == 1)
    }

    @Test("setTarget does not force when already on target")
    func setTargetNoForceWhenMatched() {
        let (controller, provider, _) = make(current: us, enabled: true)
        controller.setTarget(us)
        #expect(provider.selectCalls.isEmpty)
        #expect(controller.activationCount == 0)
    }

    @Test("a switch away is reverted to the target")
    func revertsSwitchAway() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(us)
        #expect(provider.selectCalls.isEmpty) // already on target

        // user switches away…
        provider.current = abc
        uptime.advance(by: 1.0) // outside any window
        controller.selectedSourceDidChange()

        #expect(provider.selectCalls == [us])
        #expect(provider.current == us)
        #expect(controller.activationCount == 1)
    }

    @Test("the echo of our own forced switch is ignored (idempotent)")
    func idempotentOnTargetEcho() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(us)
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange() // forces back to us, current == us now

        let callsAfterForce = provider.selectCalls.count
        // the system posts a change notification for our own switch:
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.count == callsAfterForce) // no extra force
    }

    @Test("within the suppression window, a lingering mismatch is not re-forced")
    func suppressionWindowHoldsOff() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(us)

        // a switch the force doesn't immediately reflect (no-op select)
        provider.selectIsNoOp = true
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange() // attempts force, but select is a no-op
        #expect(provider.selectCalls == [us])

        // still mismatched, but we are inside the 0.30s settle window
        uptime.advance(by: 0.1)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls == [us]) // held off — no second force
    }

    @Test("after the suppression window, a persistent mismatch is re-forced")
    func reForcesAfterWindow() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(us)

        provider.selectIsNoOp = true
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.count == 1)

        // window elapses, still wrong → re-force
        uptime.advance(by: LockController.suppressionWindow + 0.01)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.count == 2)
    }

    // MARK: - Trailing reconciliation (the deferred re-check)

    @Test("a force that doesn't take is re-forced by the trailing reconcile, with no new notification")
    func reconcileReForcesWithoutNotification() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us) // already on target → no force, nothing scheduled yet
        #expect(scheduler.pendingCount == 0)

        // A drift whose force does not take (a no-op select), leaving a *stable*
        // mismatch that raises NO further "source changed" notification — exactly
        // the case a notification-only design misses (see `reForcesAfterWindow`,
        // which needs a second notification to recover).
        provider.selectIsNoOp = true
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()      // force #1, arms one reconcile
        #expect(provider.selectCalls.count == 1)
        #expect(scheduler.pendingCount == 1)
        // Armed just past the suppression window, not inside it.
        #expect((scheduler.scheduledDelays.first ?? 0) > LockController.suppressionWindow)

        // No notification arrives; only the deferred re-check fires. It must re-force.
        uptime.advance(by: LockController.suppressionWindow + 0.01) // clear the settle window
        #expect(scheduler.fire())
        #expect(provider.selectCalls.count == 2)  // second force with NO selectedSourceDidChange
    }

    @Test("the trailing reconcile is bounded by maxReconcileRetries, not an unbounded fight")
    func reconcileRetryCapBounds() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us)

        // A mismatch the force can never win (every select is a no-op): the OS
        // keeps coercing the source right back.
        provider.selectIsNoOp = true
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()      // force #1, arms reconcile #1
        #expect(provider.selectCalls.count == 1)

        // Drain the reconcile chain. Each fired reconcile re-forces and, until the
        // cap, arms the next. A bounded design must stop arming and terminate.
        var reconciles = 0
        while scheduler.pendingCount > 0 {
            reconciles += 1
            if reconciles > 20 { break } // safety valve: an unbounded fight never drains
            uptime.advance(by: LockController.suppressionWindow + 0.01)
            scheduler.fire()
        }
        #expect(reconciles <= LockController.maxReconcileRetries) // capped, didn't run away
        #expect(scheduler.pendingCount == 0)                     // no dangling reconcile
        #expect(provider.selectCalls.count == 1 + reconciles)    // one force per fired reconcile
    }

    // MARK: - Secure-input gate (password-field policy)

    @Test("default policy: a secure-input coercion is respected (no revert), a later blur re-asserts")
    func secureInputDefaultRespectsCoercion() {
        let secure = FakeSecureInput()
        let (controller, provider, uptime) = make(current: us, enabled: true, revertsInSecureInput: false, secureInput: secure)
        controller.setTarget(us) // on target, no force

        // Secure event input is active (a password field coerced us → abc). The
        // default policy leaves the OS coercion alone.
        secure.isEnabled = true
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.isEmpty) // gate held — nothing forced
        #expect(provider.current == abc)

        // On blur secure input ends; the lock re-asserts normally (settleUntil was
        // never set, since the gate returned before any force).
        secure.isEnabled = false
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls == [us])
        #expect(provider.current == us)
    }

    @Test("opt-in policy: the lock forces even while secure input is active")
    func secureInputOptInEnforcesThrough() {
        let secure = FakeSecureInput(true) // password field active from the start
        let (controller, provider, uptime) = make(current: us, enabled: true, revertsInSecureInput: true, secureInput: secure)
        controller.setTarget(us)

        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls == [us]) // enforced through secure input
        #expect(provider.current == us)
    }

    @Test("default policy: an autonomous one-shot switch is suppressed while secure input is active")
    func switchOnceRespectsSecureInputByDefault() {
        // A `.switched` app rule / `.switchOnce` URL rule is autonomous LockIME
        // behavior, so it honors "respect secure input" like the continuous lock.
        let secure = FakeSecureInput(true) // password field active
        let (controller, provider, _) = make(current: abc, enabled: true, revertsInSecureInput: false, secureInput: secure)
        controller.switchOnce(us)
        #expect(provider.selectCalls.isEmpty) // gate held — the one-shot did not fire
        #expect(provider.current == abc)
        #expect(controller.target == nil)     // and it left no standing lock

        // Opt-in policy fires the one-shot even through secure input.
        let secureOn = FakeSecureInput(true)
        let (optIn, optInProvider, _) = make(current: abc, enabled: true, revertsInSecureInput: true, secureInput: secureOn)
        optIn.switchOnce(us)
        #expect(optInProvider.selectCalls == [us])
        #expect(optInProvider.current == us)
    }

    @Test("default policy: the lock re-asserts after secure input ends, even with NO blur notification")
    func secureInputWatchReAssertsOnBlurWithoutNotification() {
        // The blur that ends secure input does not reliably post a source-change
        // notification, so recovery must come from the secure-input poll, not an
        // event. This is the fix for the residual gap in respect mode.
        let secure = FakeSecureInput()
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(
            current: us, enabled: true, revertsInSecureInput: false, secureInput: secure, scheduler: scheduler
        )
        controller.setTarget(us) // on target, no force

        // Enter a password field: secure input on, source coerced to abc, a
        // notification fires. Respect mode declines to revert — and arms a watch.
        secure.isEnabled = true
        provider.current = abc
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.isEmpty)   // respected — nothing forced
        #expect(provider.current == abc)
        #expect(scheduler.pendingCount == 1)     // secure-input watch armed
        #expect((scheduler.scheduledDelays.last ?? -1) == LockController.secureInputPollInterval)

        // A watch tick while still in the field: still gated → re-arms, no force.
        #expect(scheduler.fire())
        #expect(provider.selectCalls.isEmpty)
        #expect(scheduler.pendingCount == 1)

        // Leave the field: secure input ends, but NO source-change notification
        // fires. The next watch tick detects it and re-asserts the lock.
        secure.isEnabled = false
        #expect(scheduler.fire())
        #expect(provider.selectCalls == [us])    // re-asserted with no notification
        #expect(provider.current == us)

        // The re-assert armed a reconcile; draining it is a no-op (on target) and
        // no further watch is armed — the poll has stopped.
        while scheduler.fire() {}
        #expect(provider.selectCalls == [us])
    }

    @Test("a secure-input watch slows down only once the user goes quiet, and speeds up on their return")
    func secureInputWatchFollowsActivity() {
        let secure = FakeSecureInput()
        let idle = FakeUptime(value: 0)
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(
            current: us, enabled: true, secureInput: secure, idle: idle, scheduler: scheduler
        )
        let fast = LockController.secureInputPollInterval
        let slow = LockController.secureInputSlowPollInterval
        controller.setTarget(us)
        secure.isEnabled = true
        provider.current = abc
        controller.selectedSourceDidChange()

        // Still typing after minutes in the field: never slows down.
        uptime.advance(by: 300)
        scheduler.fire()
        #expect(scheduler.scheduledDelays == [fast, fast])

        // Hands off for the whole quiet period: slow.
        idle.value = LockController.secureInputQuietPeriod
        scheduler.fire()
        #expect(scheduler.scheduledDelays.last == slow)

        // Any input: fast again from the next poll.
        idle.value = 0
        scheduler.fire()
        #expect(scheduler.scheduledDelays.last == fast)

        // Leaving the field still re-asserts the lock.
        secure.isEnabled = false
        scheduler.fire()
        #expect(provider.selectCalls == [us])
        #expect(provider.current == us)
    }

    @Test("an app switch returns a slow secure-input watch to the fast cadence without any user input")
    func secureInputWatchRestartsOnContextChange() {
        let secure = FakeSecureInput()
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(
            current: us, enabled: true, secureInput: secure, idle: FakeUptime(value: 600), scheduler: scheduler
        )
        controller.setTarget(us)
        secure.isEnabled = true
        provider.current = abc
        controller.selectedSourceDidChange()
        uptime.advance(by: LockController.secureInputQuietPeriod)
        scheduler.fire()
        #expect(scheduler.scheduledDelays.last == LockController.secureInputSlowPollInterval)

        // Secure input outlives the switch by a moment, so the gate still holds.
        controller.setTarget(us, bundleID: "com.foo.App")
        #expect(scheduler.scheduledDelays.last == LockController.secureInputPollInterval)
        #expect(scheduler.pendingCount == 2) // the orphaned slow poll + the new fast one

        // The orphan does nothing, even once secure input is off.
        secure.isEnabled = false
        scheduler.fire()
        #expect(provider.selectCalls.isEmpty)
        scheduler.fire()
        #expect(provider.current == us)
    }

    @Test("secure input arms no watch while the source is still on target")
    func secureInputOnTargetNeedsNoWatch() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(
            current: us, enabled: true, revertsInSecureInput: false,
            secureInput: FakeSecureInput(true), scheduler: scheduler
        )
        controller.setTarget(us)
        #expect(scheduler.pendingCount == 0)

        // The OS coerces the source later: its notification arms the watch.
        provider.current = abc
        controller.selectedSourceDidChange()
        #expect(scheduler.pendingCount == 1)

        // Back on target with the field still focused: the watch ends itself.
        provider.current = us
        scheduler.fire()
        #expect(scheduler.pendingCount == 0)
        #expect(provider.selectCalls.isEmpty)
    }

    @Test("a burst of source changes in a password field never stacks watches")
    func secureInputWatchCoalescesBursts() {
        let secure = FakeSecureInput(true)
        let scheduler = FakeScheduler()
        let (controller, _, _) = make(
            current: abc, enabled: true, revertsInSecureInput: false, secureInput: secure, scheduler: scheduler
        )
        controller.setTarget(us)
        for _ in 0..<10 { controller.selectedSourceDidChange() }
        #expect(scheduler.pendingCount == 1)
    }

    @Test("changing the target supersedes the suppression window")
    func targetChangeBypassesWindow() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        controller.setTarget(us)
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange() // forces back to us; opens settle window
        let calls = provider.selectCalls.count

        // Within the window, a NEW target must still be enforced immediately.
        controller.setTarget(abc)
        #expect(provider.selectCalls.count == calls + 1)
        #expect(provider.current == abc)
    }

    @Test("enabling while mismatched engages the lock")
    func enableEngagesLock() {
        let (controller, provider, _) = make(current: abc, enabled: false)
        controller.setTarget(us) // sets target but disabled → no force
        #expect(provider.selectCalls.isEmpty)

        controller.setEnabled(true)
        #expect(provider.selectCalls == [us])
        #expect(controller.activationCount == 1)
    }

    @Test("activation events carry source, reason, and non-negative duration")
    func emitsActivationEvents() {
        let (controller, _, _) = make(current: abc, enabled: true)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }

        controller.setTarget(us, reason: .lockEngaged)
        #expect(events.count == 1)
        #expect(events.first?.inputSource == us)
        #expect(events.first?.reason == .lockEngaged)
        #expect((events.first?.durationMs ?? -1) >= 0)
    }

    @Test("setEnabled attributes the engaging force with the given reason")
    func setEnabledReason() {
        let (controller, _, _) = make(current: abc, enabled: false)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.setTarget(us) // disabled → no force yet
        #expect(events.isEmpty)
        controller.setEnabled(true, reason: .startupApplied)
        #expect(events.first?.reason == .startupApplied)
    }

    @Test("events carry the from-source and the target's app/rule context")
    func emitsContextFields() {
        let (controller, provider, uptime) = make(current: abc, enabled: true)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }

        // Forcing abc → us records where it came from and the target's context.
        controller.setTarget(us, reason: .appActivated, bundleID: "com.foo.Bar", ruleSource: .appRule)
        #expect(events.count == 1)
        #expect(events.first?.fromSourceName == abc.rawValue) // stub name == id
        #expect(events.first?.triggeringBundleID == "com.foo.Bar")
        #expect(events.first?.ruleSource == .appRule)

        // A later revert keeps the target's context but carries its own reason
        // and the source it drifted to as the from-source.
        provider.current = pinyin
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(events.count == 2)
        #expect(events.last?.reason == .revertedSwitch)
        #expect(events.last?.triggeringBundleID == "com.foo.Bar")
        #expect(events.last?.fromSourceName == pinyin.rawValue)
    }

    @Test("a failed select does not count as an activation")
    func failedSelectNotCounted() {
        let (controller, provider, _) = make(current: abc, enabled: true)
        provider.selectSucceeds[us] = false
        controller.setTarget(us)
        #expect(provider.selectCalls == [us])
        #expect(controller.activationCount == 0)
    }

    // MARK: - One-shot switch

    @Test("switchOnce switches once and installs NO standing target")
    func switchOnceSwitchesAndLeavesNoTarget() {
        let (controller, provider, _) = make(current: abc, enabled: true)
        controller.switchOnce(us, reason: .appActivated)
        #expect(provider.selectCalls == [us])
        #expect(provider.current == us)
        #expect(controller.activationCount == 1)
        #expect(controller.target == nil) // crucial: no standing lock
    }

    @Test("switchOnce is a no-op when already on the target")
    func switchOnceNoOpWhenOnTarget() {
        let (controller, provider, _) = make(current: us, enabled: true)
        controller.switchOnce(us)
        #expect(provider.selectCalls.isEmpty)
        #expect(controller.activationCount == 0)
        #expect(controller.target == nil)
    }

    @Test("switchOnce is a no-op (no crash) when the current source is unknown")
    func switchOnceNoOpWhenCurrentNil() {
        let provider = MockInputSourceProvider(current: nil, sources: [.stub(us.rawValue)])
        let controller = LockController(provider: provider, isEnabled: true)
        controller.switchOnce(us)
        #expect(provider.selectCalls.isEmpty)
        #expect(controller.activationCount == 0)
        #expect(controller.target == nil)
    }

    @Test("after switchOnce a later source change is never reverted")
    func switchOnceDoesNotRevert() {
        let (controller, provider, uptime) = make(current: abc, enabled: true)
        controller.switchOnce(us)
        #expect(provider.selectCalls == [us])

        // User switches away, well outside any settle window.
        provider.current = abc
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls == [us]) // no revert — the user keeps abc
        #expect(provider.current == abc)
    }

    @Test("switchOnce ignores controller.isEnabled (the engine gates on config)")
    func switchOnceForcesWhileControllerDisabled() {
        // The enable path re-resolves before the controller flips on, so the
        // one-shot must fire regardless of the controller's own isEnabled.
        let (controller, provider, _) = make(current: abc, enabled: false)
        controller.switchOnce(us)
        #expect(provider.selectCalls == [us])
        #expect(controller.activationCount == 1)
    }

    @Test("a failed switchOnce select does not count")
    func switchOnceFailedSelectNotCounted() {
        let (controller, provider, _) = make(current: abc, enabled: true)
        provider.selectSucceeds[us] = false
        controller.switchOnce(us)
        #expect(provider.selectCalls == [us])
        #expect(controller.activationCount == 0)
    }

    // MARK: - One-shot confirmation

    @Test("a switchOnce that silently did not take is retried exactly once")
    func switchOnceRetriedWhenItDidNotTake() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        provider.selectIsNoOp = true // accepted, but the source never flips

        controller.switchOnce(us)
        #expect(provider.selectCalls == [us])
        #expect(scheduler.pendingCount == 1)
        // Armed just past the suppression window, like the lock's reconcile.
        #expect((scheduler.scheduledDelays.last ?? 0) > LockController.suppressionWindow)

        scheduler.fire()
        #expect(provider.selectCalls == [us, us]) // one retry
        #expect(scheduler.pendingCount == 0)      // bounded: the retry arms nothing
        #expect(controller.target == nil)         // still no standing lock
        #expect(events.count == 1)                // the retry is not logged again
        #expect(controller.activationCount == 1)
    }

    @Test("a switchOnce that took is not retried")
    func switchOnceNotRetriedWhenItTook() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        controller.switchOnce(us)
        #expect(provider.current == us)
        scheduler.fire()
        #expect(provider.selectCalls == [us])
    }

    @Test("a source change after the one-shot cancels its retry")
    func switchOnceRetryCancelledBySourceChange() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        controller.switchOnce(us)            // took
        // The user switches straight back to where the one-shot left from. The
        // source now equals `from` again, but that is their choice, not a
        // switch that failed — retrying would yank them a second time.
        provider.current = abc
        controller.selectedSourceDidChange()
        scheduler.fire()
        #expect(provider.selectCalls == [us])
        #expect(provider.current == abc)
    }

    @Test("a newer command supersedes a pending one-shot retry")
    func switchOnceRetrySupersededByNewerCommand() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.switchOnce(us)            // did not take, retry pending
        controller.switchOnce(abc)           // newer intent: stay on abc (a no-op)
        scheduler.fire()
        #expect(provider.selectCalls == [us]) // the stale one-shot is not retried
    }

    @Test("installing a lock target supersedes a pending one-shot retry")
    func switchOnceRetrySupersededByLockTarget() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.switchOnce(us)            // did not take, retry pending
        controller.setTarget(abc)            // a lock rule now owns the source
        while scheduler.fire() {}
        #expect(provider.selectCalls == [us]) // never fights the lock for `us`
    }

    @Test("enabling right after a one-shot keeps its confirmation (the engine's apply order)")
    func switchOnceRetrySurvivesEnable() {
        // `LockEngine.apply` re-resolves first — clearing the target and firing
        // the one-shot — and only then enables. Neither bracket is a new intent.
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: false, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.setTarget(nil)
        controller.switchOnce(us)
        controller.setEnabled(true)
        controller.setTarget(nil)            // a later re-resolution of the same rule
        scheduler.fire()
        #expect(provider.selectCalls == [us, us])
    }

    @Test("a rule's one-shot retry is cancelled when its context ends")
    func switchOnceRetryCancelledWhenContextEnds() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.switchOnce(us, bundleID: "com.rule.App")
        // The user moves to an ignored app before the confirmation fires.
        controller.setTarget(nil)
        controller.oneShotContextDidEnd()
        scheduler.fire()
        #expect(provider.selectCalls == [us]) // the old rule does not reach into the new app
    }

    @Test("a context that ends from the activation callback still cancels the one-shot")
    func switchOnceRetryCancelledWhenContextEndsInCallback() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        // The callback runs before the confirmation is armed, so the operation
        // must already be known as rule-bound for the context end to reach it.
        controller.onActivation = { _ in controller.oneShotContextDidEnd() }
        controller.switchOnce(us)
        while scheduler.fire() {}
        #expect(provider.selectCalls == [us])
    }

    @Test("an external command's retry survives a rule context ending")
    func commandSwitchRetrySurvivesContextEnd() {
        // A command belongs to no rule, so the engine re-resolving to "nothing
        // managed here" (its normal state without rules) must not cancel it.
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: us, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.commandSwitch(abc)
        controller.setTarget(nil)
        controller.oneShotContextDidEnd()
        scheduler.fire()
        #expect(provider.selectCalls == [abc, abc])
    }

    @Test("turning the master switch off cancels a pending one-shot retry")
    func switchOnceRetryCancelledByDisable() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.switchOnce(us)
        controller.setEnabled(false)
        scheduler.fire()
        #expect(provider.selectCalls == [us])
    }

    @Test("a newer command issued from the activation callback still supersedes the one-shot")
    func switchOnceRetrySupersededFromActivationCallback() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: abc, enabled: true, scheduler: scheduler)
        provider.selectIsNoOp = true
        // The callback runs before the one-shot arms its confirmation. A newer
        // command in there must not be outlived by the operation it replaced.
        controller.onActivation = { [abc] event in
            if event.inputSource != abc { controller.commandSwitch(abc) } // stay on abc
        }
        controller.switchOnce(us)
        while scheduler.fire() {}
        #expect(provider.selectCalls == [us])
    }

    @Test("a newer command issued from the activation callback supersedes a commandSwitch")
    func commandSwitchRetrySupersededFromActivationCallback() {
        let scheduler = FakeScheduler()
        let (controller, provider, _) = make(current: us, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.onActivation = { [us] event in
            if event.inputSource != us { controller.switchOnce(us) } // stay on us
        }
        controller.commandSwitch(abc)
        while scheduler.fire() {}
        #expect(provider.selectCalls == [abc])
    }

    @Test("default policy: a one-shot retry stands down if secure input turned on meanwhile")
    func switchOnceRetryRespectsSecureInput() {
        let scheduler = FakeScheduler()
        let secure = FakeSecureInput(false)
        let (controller, provider, _) = make(current: abc, enabled: true, secureInput: secure, scheduler: scheduler)
        provider.selectIsNoOp = true
        controller.switchOnce(us)
        secure.isEnabled = true              // a password field took focus
        scheduler.fire()
        #expect(provider.selectCalls == [us])
    }

    @Test("a commandSwitch that silently did not take is retried once, even in secure input")
    func commandSwitchRetriedWhenItDidNotTake() {
        let scheduler = FakeScheduler()
        let secure = FakeSecureInput(true)   // an explicit command is never gated
        let (controller, provider, _) = make(current: us, secureInput: secure, scheduler: scheduler)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        provider.selectIsNoOp = true

        controller.commandSwitch(abc)
        #expect(provider.selectCalls == [abc])
        scheduler.fire()
        #expect(provider.selectCalls == [abc, abc])
        #expect(scheduler.pendingCount == 0)
        #expect(events.count == 1)
    }

    @Test("a commandSwitch a standing lock reverted is not retried")
    func commandSwitchRetryYieldsToLock() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us)             // lock on us (already there)
        uptime.advance(by: 1.0)
        controller.commandSwitch(abc)        // transient switch away
        controller.selectedSourceDidChange() // the lock reverts it to us
        #expect(provider.current == us)
        let callsAfterRevert = provider.selectCalls
        while scheduler.fire() {}
        // `us` is where the command left from, but the lock put it back on
        // purpose: the command must not be replayed against the lock.
        #expect(provider.selectCalls == callsAfterRevert)
        #expect(provider.current == us)
    }

    @Test("switchOnce emits one event with the rule context and given reason")
    func switchOnceEmitsContext() {
        let (controller, _, _) = make(current: abc, enabled: true)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.switchOnce(us, reason: .urlMatched, bundleID: "com.foo.Bar", ruleSource: .urlRule, matchedHost: "github.com")
        #expect(events.count == 1)
        #expect(events.first?.inputSource == us)
        #expect(events.first?.reason == .urlMatched)
        #expect(events.first?.ruleSource == .urlRule)
        #expect(events.first?.triggeringBundleID == "com.foo.Bar")
        #expect(events.first?.matchedHost == "github.com")
        #expect(events.first?.fromSourceName == abc.rawValue)
    }

    // MARK: - Conflict backoff (dueling IME managers)

    /// Drive one full fight burst: an opponent that re-asserts `abc` the moment
    /// we force `us` back (a game's built-in IME switcher). Runs
    /// `maxConflictReverts` corrected reverts plus the one more attempt that
    /// fills the window and pauses; extra rounds inside an already-active pause
    /// are harmless no-ops, so the helper works mid-test too. Leaves the
    /// opponent holding `abc`.
    private func fight(_ controller: LockController, _ provider: MockInputSourceProvider, _ uptime: FakeUptime) {
        for _ in 0...LockController.maxConflictReverts {
            provider.current = abc
            uptime.advance(by: LockController.suppressionWindow + 0.01)
            controller.selectedSourceDidChange()
        }
    }

    @Test("a programmatic revert fight trips the conflict detector and pauses enforcement")
    func conflictFightPausesEnforcement() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.setTarget(us, bundleID: "net.java.openjdk.cmd", ruleSource: .globalDefault) // on target, no force

        // Each revert is corrected while the window is still filling…
        for round in 1...LockController.maxConflictReverts {
            provider.current = abc
            uptime.advance(by: LockController.suppressionWindow + 0.01)
            controller.selectedSourceDidChange()
            #expect(provider.selectCalls.count == round)
        }

        // …then the window is full: the next revert pauses instead of forcing.
        provider.current = abc
        uptime.advance(by: LockController.suppressionWindow + 0.01)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.count == LockController.maxConflictReverts)
        #expect(provider.current == abc)               // the opponent keeps the source

        // The pause is announced as the one non-switch diagnostic event, carrying
        // the lock's context — and it is NOT counted as an activation.
        let pause = events.last
        #expect(pause?.reason == .conflictPaused)
        #expect(pause?.inputSource == us)
        #expect(pause?.fromSourceName == nil)
        #expect(pause?.triggeringBundleID == "net.java.openjdk.cmd")
        #expect(pause?.ruleSource == .globalDefault)
        #expect(controller.activationCount == LockController.maxConflictReverts)

        // While paused, further external changes are left alone entirely.
        uptime.advance(by: 1.0)
        controller.selectedSourceDidChange()
        #expect(provider.selectCalls.count == LockController.maxConflictReverts)
    }

    @Test("the conflict pause expires via a scheduled wakeup and re-asserts, with no notification")
    func conflictPauseExpiryReAsserts() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us)
        fight(controller, provider, uptime)
        #expect(provider.current == abc)
        // The expiry wakeup is armed for the pause length (plus the epsilon).
        #expect(scheduler.scheduledDelays.last == LockController.conflictBackoffInterval + 0.02)

        // The reconcile armed by the fight's first force fires mid-pause: it must
        // respect the pause and change nothing.
        uptime.advance(by: LockController.suppressionWindow + 0.01)
        #expect(scheduler.fire())
        #expect(provider.current == abc)

        // Ride past the pause: the expiry wakeup re-runs enforcement and
        // re-asserts the lock even though no further notification ever arrived.
        uptime.advance(by: LockController.conflictBackoffInterval + 0.02)
        #expect(scheduler.fire())
        #expect(provider.current == us)
    }

    @Test("consecutive pauses in one context escalate; a context change resets the backoff")
    func conflictBackoffEscalatesAndResets() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us, bundleID: "com.game.a")

        fight(controller, provider, uptime)            // burst #1 → base pause
        #expect(scheduler.scheduledDelays.last == LockController.conflictBackoffInterval + 0.02)

        // Drain burst #1: the pending reconcile respects the pause; the expiry
        // then re-asserts the lock.
        uptime.advance(by: LockController.suppressionWindow + 0.01)
        #expect(scheduler.fire())                      // reconcile: no-op (paused)
        uptime.advance(by: LockController.conflictBackoffInterval + 0.02)
        #expect(scheduler.fire())                      // expiry: re-asserts us
        #expect(provider.current == us)

        fight(controller, provider, uptime)            // burst #2, same context → doubled
        #expect(scheduler.scheduledDelays.last == 2 * LockController.conflictBackoffInterval + 0.02)

        // Drain burst #2 (reconcile from the re-assert force, then this expiry).
        uptime.advance(by: 2 * LockController.conflictBackoffInterval + 0.02)
        #expect(scheduler.fire())                      // reconcile: past the pause → re-forces us
        #expect(scheduler.fire())                      // expiry: already satisfied → no-op
        #expect(provider.current == us)

        // A new frontmost app is a fresh enforcement context: escalation resets.
        controller.setTarget(us, bundleID: "com.editor.b")
        fight(controller, provider, uptime)            // burst #3 → back to the base pause
        #expect(scheduler.scheduledDelays.last == LockController.conflictBackoffInterval + 0.02)
    }

    @Test("occasional manual flips never trip the conflict detector")
    func slowRevertsNeverPause() {
        let (controller, provider, uptime) = make(current: us, enabled: true)
        var events: [ActivationEvent] = []
        controller.onActivation = { events.append($0) }
        controller.setTarget(us)

        // A flip every couple of seconds — a human re-trying, not a programmatic
        // fight. The rolling window never fills, so every drift is corrected.
        for round in 1...8 {
            provider.current = abc
            uptime.advance(by: 2.0)
            controller.selectedSourceDidChange()
            #expect(provider.selectCalls.count == round)
        }
        #expect(!events.contains { $0.reason == .conflictPaused })
    }

    @Test("flipping the master switch forgets the conflict pause and re-engages at once")
    func toggleClearsConflictPause() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us)
        fight(controller, provider, uptime)
        #expect(provider.current == abc)               // paused; the opponent holds the source

        controller.setEnabled(false)
        controller.setEnabled(true)                    // a deliberate re-engage
        #expect(provider.current == us)                // enforced immediately, pause forgotten
    }

    @Test("a cleared fight orphans its expiry wakeup; the next pause arms a fresh one")
    func staleExpiryWakeupOrphaned() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us, bundleID: "com.game.a")
        fight(controller, provider, uptime)            // pause #1: reconcile + expiry pending
        let pendingAfterPause1 = scheduler.pendingCount

        // Mid-pause, the user cmd-tabs away and back: each context change clears
        // the fight, orphaning pause #1's still-in-flight expiry wakeup.
        controller.setTarget(us, bundleID: "com.other")
        controller.setTarget(us, bundleID: "com.game.a")
        fight(controller, provider, uptime)            // pause #2 must arm ITS OWN wakeup —
        // — a bare coalescing flag would swallow it while the stale one is in flight.
        #expect(scheduler.pendingCount == pendingAfterPause1 + 1)
        #expect(scheduler.scheduledDelays.last == LockController.conflictBackoffInterval + 0.02)

        // The stale wakeup fires mid-pause #2: it must be inert — no enforcement,
        // no re-arm — because its generation is gone.
        uptime.advance(by: 1.0)
        let calls = provider.selectCalls.count
        #expect(scheduler.fire())                      // pause #1's reconcile: no-op (paused)
        #expect(scheduler.fire())                      // pause #1's expiry: orphaned → dropped
        #expect(provider.selectCalls.count == calls)
        #expect(scheduler.pendingCount == 1)           // only pause #2's own wakeup remains

        // …which fires past the pause and recovers the lock.
        uptime.advance(by: LockController.conflictBackoffInterval)
        #expect(scheduler.fire())
        #expect(provider.current == us)
    }

    @Test("a fight that resumes after a long quiet stretch starts from the base pause again")
    func conflictEscalationDecaysAfterQuiet() {
        let scheduler = FakeScheduler()
        let (controller, provider, uptime) = make(current: us, enabled: true, scheduler: scheduler)
        controller.setTarget(us, bundleID: "com.game.a")

        fight(controller, provider, uptime)            // pause #1 (base)
        uptime.advance(by: LockController.suppressionWindow + 0.01)
        #expect(scheduler.fire())                      // reconcile: no-op (paused)
        uptime.advance(by: LockController.conflictBackoffInterval + 0.02)
        #expect(scheduler.fire())                      // expiry: re-asserts us
        #expect(provider.current == us)

        fight(controller, provider, uptime)            // an immediate re-fight → doubled
        #expect(scheduler.scheduledDelays.last == 2 * LockController.conflictBackoffInterval + 0.02)

        // Drain pause #2 fully, then a long healthy stretch with the lock held.
        uptime.advance(by: 2 * LockController.conflictBackoffInterval + 0.02)
        while scheduler.fire() {}
        #expect(provider.current == us)
        uptime.advance(by: 3600)                       // an hour of peace in the same app

        fight(controller, provider, uptime)            // a NEW episode, not a lost retry
        #expect(scheduler.scheduledDelays.last == LockController.conflictBackoffInterval + 0.02)
    }
}
