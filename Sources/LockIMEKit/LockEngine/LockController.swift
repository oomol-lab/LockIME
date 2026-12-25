import Carbon
import Foundation

/// The heart of LockIME: a small state machine that keeps the active input
/// source pinned to a target, debouncing against its own forced switches.
///
/// Anti-loop design (mirrors InputSourcePro):
///  1. On a change, if the current source already equals the target, do nothing
///     (idempotent — this absorbs the echo of our own `select`).
///  2. Otherwise, if we are still inside the suppression window of a recent
///     force, do nothing (let the switch settle).
///  3. Only a *verified* mismatch outside the window triggers a re-force.
///
/// Because the machine is otherwise purely event-driven (it acts only when the
/// system posts a "selected source changed" notification), a mismatch that goes
/// *stable* with no follow-up notification — a flaky CJKV `select` that didn't
/// take, or a secure/password field re-coercing ABC — would sit off-target
/// forever. Every `force` therefore arms a bounded **trailing reconcile** that
/// re-checks once the settle window closes, even absent any new notification.
@MainActor
public final class LockController {
    /// How long after a forced switch to ignore further change notifications.
    public static let suppressionWindow: TimeInterval = 0.30

    /// Cap on consecutive reconcile-driven re-forces before the controller stops
    /// re-arming, so a target the OS keeps overriding (a secure field that keeps
    /// re-coercing) degrades to a brief flicker instead of an unbounded fight.
    /// The budget refills when the lock is observed satisfied or the target
    /// changes.
    public static let maxReconcileRetries = 3

    /// How often to poll for macOS secure event input turning off while we are
    /// respecting it (default policy). Leaving a password field *ends* secure
    /// input but does **not** reliably post a source-change notification, so the
    /// lock cannot re-assert on the event path alone — we poll instead, but only
    /// while a secure field keeps us gated, and stop as soon as it ends. Cheap
    /// (an `IsSecureEventInputEnabled()` syscall) and short-lived (a password
    /// field's focus lifetime).
    public static let secureInputPollInterval: TimeInterval = 0.5

    /// How long everything must be quiet (no user input, no source or app
    /// change) before that poll slows down. Secure input can also stay on for
    /// hours, e.g. on the lock screen, and leaving a field takes user input.
    public static let secureInputQuietPeriod: TimeInterval = 30

    /// The poll interval once quiet. With the scheduler's slack, the lock still
    /// re-asserts within 2 seconds of a user who returns and leaves the field
    /// at once.
    public static let secureInputSlowPollInterval: TimeInterval = 1.8

    /// Rolling window over which `.revertedSwitch` corrective forces count as
    /// one continuous fight. Sized to catch a programmatic opponent (which
    /// reverts our force within a second or two at most) while staying above
    /// any plausible cadence of deliberate manual flips.
    public static let conflictWindow: TimeInterval = 5.0

    /// Corrective re-forces allowed within `conflictWindow` before the
    /// controller concludes another process is programmatically managing the
    /// source (e.g. a game's built-in IME switcher re-asserting ABC in
    /// gameplay) and pauses enforcement instead of fighting an unwinnable
    /// tug-of-war. `maxReconcileRetries` cannot bound that fight: every force
    /// that *takes* raises its own echo, which satisfies the lock and refills
    /// the reconcile budget before the opponent reverts again.
    public static let maxConflictReverts = 4

    /// The first conflict pause. Long enough to end the visible flapping at
    /// once, short enough that a lock a *human* out-mashed (the false-positive
    /// case) recovers promptly.
    public static let conflictBackoffInterval: TimeInterval = 10

    /// Escalation cap: each consecutive pause in the same enforcement context
    /// doubles the interval (a persistent manager like a game keeps winning the
    /// re-try at every expiry), never past this.
    public static let maxConflictBackoffInterval: TimeInterval = 120

    /// Production default for the secure-input probe: the process-GLOBAL Carbon
    /// flag. Injected (see `init`) so tests drive it deterministically. Declared
    /// `public static` so it can serve as a default argument at external call
    /// sites (e.g. `LockEngine.init`).
    public static let defaultIsSecureInputEnabled: @MainActor () -> Bool = { IsSecureEventInputEnabled() }

    /// Production default for the idle probe: seconds since the last keyboard,
    /// pointer, or synthetic input event in this login session. Needs no
    /// permission and reveals nothing about the event itself.
    public static let defaultIdleTime: @MainActor () -> TimeInterval = {
        // `~0` is `kCGAnyInputEventType`, which Swift does not import.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Production default for the reconcile scheduler: run `work` on the main
    /// actor after `delay` (mirrors `LockEngine.urlPollTask`'s Task+sleep style).
    public static let defaultScheduler: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        Task { @MainActor in
            // A little slack lets the system coalesce the wakeup with others.
            try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay * 0.1))
            work()
        }
    }

    private let provider: any InputSourceProviding
    private let uptime: @MainActor () -> TimeInterval
    private let clock: @MainActor () -> Date

    public private(set) var target: InputSourceID?
    public private(set) var isEnabled: Bool
    public private(set) var activationCount: Int = 0

    /// Invoked on every successful forced switch (for logging / UI counters).
    public var onActivation: (@MainActor (ActivationEvent) -> Void)?

    private var settleUntil: TimeInterval = 0

    /// Whether the lock keeps enforcing while macOS **secure event input** is
    /// active. `false` (default) respects the OS's ASCII coercion in
    /// password/secure fields. Set from config via `setSecureInputPolicy`.
    private var revertsInSecureInput: Bool
    /// Process-global "is secure event input on right now" probe.
    private let isSecureInputEnabled: @MainActor () -> Bool
    /// "How long since the user last touched anything" probe.
    private let idleTime: @MainActor () -> TimeInterval
    /// Defers the trailing reconcile past the settle window.
    private let scheduler: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    /// Consecutive reconcile-driven re-forces since the lock was last satisfied
    /// or the target last changed. Bounded by `maxReconcileRetries`.
    private var reconcileRetries = 0
    /// Coalesces overlapping reconcile schedules into a single in-flight check.
    private var pendingRecheck = false
    /// Coalesces overlapping secure-input watches into a single in-flight poll.
    private var secureWatchPending = false
    /// Whether the in-flight poll was armed at the slow interval.
    private var secureWatchIsSlow = false
    /// Uptime of the last source or context change (see `secureInputQuietPeriod`).
    private var secureWatchLastChange: TimeInterval = 0
    /// Invalidates an in-flight slow poll when the watch returns to the fast
    /// cadence (the scheduler is fire-and-forget; see `conflictExpiryGeneration`).
    private var secureWatchGeneration = 0
    /// Uptime stamps of recent `.revertedSwitch` corrective forces, pruned to
    /// `conflictWindow`. A full window means the lock is fighting another IME
    /// manager, not correcting isolated drift.
    private var conflictRevertTimes: [TimeInterval] = []
    /// While `uptime()` is below this, enforcement is paused (conflict backoff).
    private var conflictBackoffUntil: TimeInterval = 0
    /// Consecutive conflict pauses in the current enforcement context; each one
    /// doubles the next pause, up to `maxConflictBackoffInterval`. Reset with
    /// the rest of the conflict state whenever the context changes.
    private var consecutiveConflictPauses = 0
    /// Invalidates in-flight backoff-expiry wakeups: each armed wakeup captures
    /// the generation at schedule time and no-ops if it has moved on (a newer
    /// pause re-armed, or the fight was cleared). A bare "pending" flag cannot
    /// do this — the production scheduler is fire-and-forget, so a stale
    /// long-delay wakeup would keep a *fresh, shorter* pause from arming its
    /// own, leaving the lock un-asserted until the stale one finally fired.
    private var conflictExpiryGeneration = 0

    /// Invalidates an in-flight one-shot confirmation (see
    /// `scheduleOneShotConfirmation`). Bumped by whatever supersedes the
    /// one-shot's intent — a newer one-shot or command, a lock taking over the
    /// source (a non-nil target, an enforcing force), the master switch turning
    /// off, and every observed source change — so only an untouched,
    /// silently-failed one-shot switch is ever retried.
    ///
    /// Deliberately *not* bumped by calls that carry no new intent, because
    /// the engine makes them around every one-shot: `apply` enables right
    /// after re-resolving (which is what fired the one-shot), and each
    /// re-resolution of a one-shot rule first clears the standing target. A
    /// cleared target alone therefore says nothing; the engine reports a rule
    /// context that genuinely ended through `oneShotContextDidEnd`.
    private var oneShotGeneration = 0
    /// Whether the newest one-shot operation belongs to a *rule*
    /// (`switchOnce`) rather than an external command (`commandSwitch`). Only
    /// the former is tied to the context that fired it. Recorded when the
    /// operation *begins*, alongside its generation, so a context that ends
    /// from inside the activation callback still cancels it.
    private var oneShotIsRuleBound = false

    /// Context describing where the current `target` came from, set alongside it
    /// by `setTarget` and attached to every event the target produces (including
    /// later reverts), so a log row can name the app and rule behind the lock.
    private var targetBundleID: String?
    private var targetRuleSource: RuleSource?
    private var targetMatchedHost: String?

    public init(
        provider: any InputSourceProviding,
        isEnabled: Bool = false,
        revertsInSecureInput: Bool = false,
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        clock: @escaping @MainActor () -> Date = { Date() },
        isSecureInputEnabled: @escaping @MainActor () -> Bool = LockController.defaultIsSecureInputEnabled,
        idleTime: @escaping @MainActor () -> TimeInterval = LockController.defaultIdleTime,
        scheduler: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = LockController.defaultScheduler
    ) {
        self.provider = provider
        self.isEnabled = isEnabled
        self.revertsInSecureInput = revertsInSecureInput
        self.uptime = uptime
        self.clock = clock
        self.isSecureInputEnabled = isSecureInputEnabled
        self.idleTime = idleTime
        self.scheduler = scheduler
    }

    // MARK: - Public commands

    /// Engage or disengage locking. Engaging while mismatched forces immediately.
    /// `reason` lets the caller attribute the engaging force (e.g. a master
    /// toggle vs a startup restore), since `setTarget`'s force may be suppressed
    /// while still disabled and this is what actually enforces on enable.
    public func setEnabled(_ on: Bool, reason: ActivationReason = .lockEngaged) {
        isEnabled = on
        if !on { oneShotGeneration += 1 }
        // Flipping the master switch is a deliberate (re-)engagement: forget any
        // conflict pause and give enforcement one fresh try.
        clearConflictState()
        restartSecureInputWatch()
        guard on else { return }
        enforceIfNeeded(reason: reason)
    }

    /// Thread the secure-input policy from config. `false` (default) respects the
    /// OS's ASCII coercion in password/secure fields; `true` keeps enforcing the
    /// locked target even while secure event input is active. Pure policy — it
    /// does not itself force; the next enforcement honors the new value.
    public func setSecureInputPolicy(revertsInSecureInput: Bool) {
        self.revertsInSecureInput = revertsInSecureInput
    }

    /// Set (or clear) the locked target, plus the context describing where it
    /// came from. A non-nil target that differs from the current source is
    /// enforced immediately.
    public func setTarget(
        _ id: InputSourceID?,
        reason: ActivationReason = .lockEngaged,
        bundleID: String? = nil,
        ruleSource: RuleSource? = nil,
        matchedHost: String? = nil
    ) {
        let changed = id != target
        if id != nil { oneShotGeneration += 1 }
        // The conflict detector is scoped to one (target, app) enforcement
        // context: a new target *or* a new frontmost app is a fresh fight, so an
        // opponent met in one app (a game managing the IME itself) must not keep
        // the lock paused anywhere else.
        if changed || bundleID != targetBundleID {
            clearConflictState()
            restartSecureInputWatch()
        }
        target = id
        targetBundleID = bundleID
        targetRuleSource = ruleSource
        targetMatchedHost = matchedHost
        // A genuinely new target supersedes any in-flight suppression window
        // (which only guarded re-forcing the *previous* target), so enforce now.
        // It is also a fresh enforcement context, so refill the reconcile budget.
        if changed { settleUntil = 0; reconcileRetries = 0 }
        enforceIfNeeded(reason: reason)
    }

    /// Perform a **one-shot** switch to `id` without installing a standing lock.
    ///
    /// Unlike `setTarget`, this clears `target` (so `selectedSourceDidChange` has
    /// nothing to revert to — the user may freely switch away afterward) and
    /// forces the source exactly once, only if it actually differs. It deliberately
    /// does **not** consult `isEnabled`: the engine gates the call on the *config*
    /// being enabled, which it knows synchronously, whereas the controller's own
    /// `isEnabled` lags during the enable path (`apply` enables only after
    /// re-resolving). The switch is still logged and counted like any forced
    /// switch, via the same `force` path.
    public func switchOnce(
        _ id: InputSourceID,
        reason: ActivationReason = .appActivated,
        bundleID: String? = nil,
        ruleSource: RuleSource? = nil,
        matchedHost: String? = nil
    ) {
        oneShotGeneration += 1
        let generation = oneShotGeneration
        oneShotIsRuleBound = true
        // A one-shot switch never holds the lock: drop any standing target so a
        // later "source changed" notification is a no-op.
        target = nil
        targetBundleID = bundleID
        targetRuleSource = ruleSource
        targetMatchedHost = matchedHost
        settleUntil = 0
        // Respect macOS secure input the same way the continuous lock does: in
        // the default policy, an autonomous one-shot (a `.switched` app rule or a
        // `.switchOnce` URL rule) must not change the source while a secure/
        // password field holds focus. The standing lock is still cleared above,
        // so this only declines the switch, never leaves a stale lock. (The
        // explicit `lockime://switch-source` API — `commandSwitch` — is a
        // deliberate external command and is intentionally *not* gated.)
        if !revertsInSecureInput, isSecureInputEnabled() { return }
        guard let current = provider.currentSourceID() else { return }
        guard current != id else { return } // already there → nothing to switch
        guard force(id, reason: reason, from: current) else { return }
        // No standing target means no trailing reconcile, so confirm the
        // one-shot on its own.
        scheduleOneShotConfirmation(id, from: current, ruleBound: true, generation: generation)
    }

    /// The engine resolved to something other than the rule that fired the last
    /// one-shot — a context that manages nothing (an ignored app, no rule at
    /// all), or a *different* one-shot rule that is not firing because it was
    /// already consumed (focus returning to an app from a launcher). The rule
    /// behind the pending confirmation no longer applies, so it must not select
    /// its source in the new context, least of all in an app the user told
    /// LockIME to leave alone. Clearing the target cannot signal this by
    /// itself: the engine also clears it on every re-resolution of the *same*
    /// one-shot rule, which must keep the confirmation. An external command's
    /// confirmation belongs to no rule context and is left armed.
    public func oneShotContextDidEnd() {
        if oneShotIsRuleBound { oneShotGeneration += 1 }
    }

    /// Perform a **transient** switch for an external command (the
    /// `lockime://switch-source` URL API), independent of the standing lock.
    ///
    /// Unlike `switchOnce`, this does **not** clear or adopt the lock `target` or
    /// its context. It also **clears** the suppression window (`settleUntil = 0`)
    /// instead of extending it: if a continuous lock is active and targets a
    /// different source, the change notification this switch raises must not be
    /// shielded by a *prior* force's still-open settle window — otherwise the API
    /// switch could stick. Cleared, the lock reverts it promptly and stays
    /// authoritative (that revert is logged separately as `.revertedSwitch`).
    /// No-ops when already on `id`. The switch itself is always logged/counted at
    /// the moment it takes effect, even if a lock then reverts it.
    public func commandSwitch(_ id: InputSourceID) {
        oneShotGeneration += 1
        let generation = oneShotGeneration
        oneShotIsRuleBound = false
        guard let current = provider.currentSourceID(), current != id else { return }
        let start = uptime()
        let fromName = provider.source(for: current)?.localizedName ?? current.rawValue
        guard provider.select(id) else { return }
        // Clear any inherited suppression window so a standing lock's revert
        // (driven by the change notification this select raises) is not muffled.
        settleUntil = 0
        activationCount += 1
        let name = provider.source(for: id)?.localizedName ?? id.rawValue
        let durationMs = max(0, (uptime() - start) * 1000)
        // A command switch belongs to no rule, so it carries no app/rule context.
        onActivation?(
            ActivationEvent(
                timestamp: clock(),
                inputSource: id,
                inputSourceName: name,
                reason: .apiCommand,
                durationMs: durationMs,
                fromSourceName: fromName
            )
        )
        // A command switch arms no reconcile either. An explicit external
        // command is not gated on secure input, and neither is its retry.
        scheduleOneShotConfirmation(id, from: current, ruleBound: false, generation: generation)
    }

    /// Call when the system posts a "selected input source changed" notification.
    public func selectedSourceDidChange() {
        // The source moved — our one-shot took, or someone else switched. Either
        // way a pending one-shot confirmation has nothing left to retry.
        oneShotGeneration += 1
        restartSecureInputWatch()
        enforceIfNeeded(reason: .revertedSwitch)
    }

    // MARK: - Core state machine

    private func enforceIfNeeded(reason: ActivationReason) {
        guard isEnabled, let target else { return }
        // Respect macOS secure event input unless the user opted into enforcing
        // in password fields. While a secure field holds focus the OS coerces
        // the layout to ASCII; by default we leave that alone. NOTE:
        // `IsSecureEventInputEnabled()` is process-GLOBAL — true whenever *any*
        // app holds secure input, not scoped to our frontmost field. This single
        // gate covers both the notification path and the reconcile path.
        //
        // Crucially, leaving the field *ends* secure input but does NOT reliably
        // post a source-change notification, so the event path alone would leave
        // the lock un-asserted (stuck on ABC) after blur. Arm a poll that
        // re-checks once secure input turns off; it self-cancels the moment the
        // field is gone (enforceIfNeeded then falls through and re-asserts).
        // While still on target there is nothing to re-assert, so no poll: the
        // coercion that would change that posts a notification, landing here.
        if !revertsInSecureInput, isSecureInputEnabled() {
            if provider.currentSourceID() != target { scheduleSecureInputWatch() }
            return
        }
        // Conflict backoff: a recent tug-of-war conceded the source to the other
        // manager for a bounded pause — stand down until it expires (the expiry
        // wakeup then re-runs this decision).
        if uptime() < conflictBackoffUntil { return }
        guard let current = provider.currentSourceID() else { return }
        if current == target {                 // (1) idempotent — absorbs our echo;
            reconcileRetries = 0               //     lock satisfied → refill budget
            return
        }
        if uptime() < settleUntil { return }   // (2) recent force still settling
        // (3) verified mismatch → re-force. But a reverted-switch correction that
        // keeps recurring is a fight with another IME manager: once the rolling
        // window fills, pause instead of flapping (see the conflict backoff).
        if reason == .revertedSwitch, registerConflictRevert() {
            enterConflictBackoff()
            return
        }
        oneShotGeneration += 1 // the lock is taking the source: no one-shot retry
        force(target, reason: reason, from: current)
    }

    // MARK: - Conflict backoff (dueling IME managers)

    /// Record one `.revertedSwitch` corrective force at "now" and report whether
    /// the rolling window is already full — i.e. the correction about to run
    /// would be one more round of a programmatic fight, not an isolated drift.
    private func registerConflictRevert() -> Bool {
        let now = uptime()
        conflictRevertTimes.removeAll { now - $0 > Self.conflictWindow }
        guard conflictRevertTimes.count < Self.maxConflictReverts else { return true }
        conflictRevertTimes.append(now)
        return false
    }

    /// Enter (or escalate) the pause: the opponent keeps the source until the
    /// backoff expires, when a scheduled wakeup re-runs the enforcement decision
    /// — so a vanished opponent (the game quit, the user left the fight) is
    /// recovered from even if no further notification ever arrives. Emits the
    /// one **non-switch** event (`.conflictPaused`, not counted as an
    /// activation) so the log can tell the user why the lock stood down.
    private func enterConflictBackoff() {
        guard let target else { return }
        // A fight that resumes long after the previous pause ended is a new
        // episode — the lock held fine in between — not the opponent winning
        // the retry at expiry, so escalation starts over from the base pause.
        // (`conflictBackoffUntil` is the previous pause's end; a fresh context
        // holds 0, which trivially resets.)
        if uptime() - conflictBackoffUntil > Self.conflictWindow {
            consecutiveConflictPauses = 0
        }
        let interval = min(
            Self.conflictBackoffInterval * pow(2, Double(consecutiveConflictPauses)),
            Self.maxConflictBackoffInterval
        )
        consecutiveConflictPauses += 1
        conflictBackoffUntil = uptime() + interval
        conflictRevertTimes.removeAll()
        scheduleConflictExpiry(after: interval + 0.02)
        onActivation?(
            ActivationEvent(
                timestamp: clock(),
                inputSource: target,
                inputSourceName: provider.source(for: target)?.localizedName ?? target.rawValue,
                reason: .conflictPaused,
                durationMs: 0,
                fromSourceName: nil,
                triggeringBundleID: targetBundleID,
                ruleSource: targetRuleSource,
                matchedHost: targetMatchedHost
            )
        )
    }

    /// Arm the wakeup for the pause running out. Bumping the generation first
    /// invalidates any earlier in-flight wakeup, so exactly one — the newest —
    /// is ever live.
    private func scheduleConflictExpiry(after delay: TimeInterval) {
        conflictExpiryGeneration += 1
        let generation = conflictExpiryGeneration
        scheduler(delay) { [weak self] in
            self?.performConflictExpiry(generation: generation)
        }
    }

    /// The pause ran out — or the machine slept through it (`uptime()` excludes
    /// sleep while the scheduler's clock does not), in which case re-arm for the
    /// remainder. Re-runs the enforcement decision: a still-fighting opponent
    /// re-fills the window and escalates the next pause; a vanished one lets the
    /// lock re-assert and stay.
    private func performConflictExpiry(generation: Int) {
        // A superseded wakeup (a newer pause re-armed, or the fight was
        // cleared) is inert — the current generation's wakeup owns recovery.
        guard generation == conflictExpiryGeneration else { return }
        let remaining = conflictBackoffUntil - uptime()
        guard remaining <= 0 else {
            scheduleConflictExpiry(after: remaining + 0.02)
            return
        }
        enforceIfNeeded(reason: .revertedSwitch)
    }

    /// Forget the fight: the enforcement context changed (new target or app) or
    /// the master switch was deliberately flipped, so the next mismatch starts
    /// from a clean window and an unescalated pause.
    private func clearConflictState() {
        conflictRevertTimes.removeAll()
        conflictBackoffUntil = 0
        consecutiveConflictPauses = 0
        conflictExpiryGeneration += 1 // orphan any in-flight expiry wakeup
    }

    /// Arm one deferred re-check just past the settle window. Skipped when there
    /// is no standing target (a one-shot switch releases the lock), a check is
    /// already pending (coalesce a burst into one), or the retry budget is spent
    /// (bound a losing fight). Called from `force`, so every lock force gets a
    /// trailing "did it actually stick?" probe.
    private func scheduleReconcileCheck() {
        guard target != nil, !pendingRecheck else { return }
        guard reconcileRetries < Self.maxReconcileRetries else { return }
        reconcileRetries += 1
        pendingRecheck = true
        scheduler(Self.suppressionWindow + 0.02) { [weak self] in
            self?.performReconcileCheck()
        }
    }

    /// The deferred re-check. Clears the pending flag *first* (so a re-force may
    /// arm the next link in the chain), then re-runs the enforcement decision.
    /// Routed through `enforceIfNeeded` — never a raw `force` — so it honors the
    /// secure-input gate, the settle window, and the satisfied-lock budget reset.
    private func performReconcileCheck() {
        pendingRecheck = false
        enforceIfNeeded(reason: .revertedSwitch)
    }

    /// Arm one deferred "did the one-shot actually take?" probe for a switch
    /// that installs no standing lock (`switchOnce`, `commandSwitch`). Those
    /// paths have no target, so the trailing reconcile never covers them — and
    /// an accepted `select` is not proof: a key-focus selection is acknowledged
    /// by the focused app before the system reports the source, and a flaky
    /// CJKV select can return success without flipping anything. Without this
    /// the old source would simply stay active behind a logged switch.
    ///
    /// `generation` is the one the operation captured when it *began*, before
    /// the select and the activation callback. If either moved it on — the
    /// callback issued a newer command, say — nothing is armed: handing the
    /// older operation a fresh generation here would let it outlive the intent
    /// that replaced it.
    private func scheduleOneShotConfirmation(
        _ id: InputSourceID,
        from: InputSourceID,
        ruleBound: Bool,
        generation: Int
    ) {
        guard generation == oneShotGeneration else { return }
        scheduler(Self.suppressionWindow + 0.02) { [weak self] in
            self?.performOneShotConfirmation(
                id, from: from, ruleBound: ruleBound, generation: generation
            )
        }
    }

    /// Retry the one-shot **once**, and only if nothing has superseded it (see
    /// `oneShotGeneration`) and the source still sits exactly where the switch
    /// left from. That
    /// keeps it from ever turning into a standing lock or yanking a user who
    /// switched away again. The retry is not logged or counted — the switch
    /// already was — and goes back through `select`, where the provider uses
    /// the public API for a selection the system never confirmed.
    private func performOneShotConfirmation(
        _ id: InputSourceID,
        from: InputSourceID,
        ruleBound: Bool,
        generation: Int
    ) {
        guard generation == oneShotGeneration else { return }
        // A rule's autonomous one-shot honors secure input like the lock does;
        // an explicit external command is never gated, and neither is its retry.
        if ruleBound, !revertsInSecureInput, isSecureInputEnabled() { return }
        guard provider.currentSourceID() == from else { return }
        provider.select(id)
    }

    /// Arm a single poll for secure event input turning off. Only ever called
    /// from the respect-mode gate, so it runs exclusively while a secure field
    /// keeps the lock suppressed. Coalesced to one in-flight poll.
    private func scheduleSecureInputWatch() {
        guard !secureWatchPending else { return }
        secureWatchPending = true
        let quietTime = min(idleTime(), uptime() - secureWatchLastChange)
        secureWatchIsSlow = quietTime >= Self.secureInputQuietPeriod
        let generation = secureWatchGeneration
        scheduler(secureWatchIsSlow ? Self.secureInputSlowPollInterval : Self.secureInputPollInterval) { [weak self] in
            self?.performSecureInputWatch(generation: generation)
        }
    }

    /// Return the watch to its fast cadence: the source or the enforcement
    /// context just changed, so secure input may be about to end (it can outlive
    /// an app switch by a moment), even if no user input was seen. An in-flight
    /// slow poll is orphaned so the caller's enforcement can arm a fast one; an
    /// in-flight fast poll is kept, so a burst of changes never stacks wakeups.
    private func restartSecureInputWatch() {
        if secureWatchPending, secureWatchIsSlow {
            secureWatchGeneration += 1
            secureWatchPending = false
        }
        secureWatchLastChange = uptime()
    }

    /// A poll tick: re-run the enforcement decision. If secure input is still on
    /// (still gated), `enforceIfNeeded` re-arms this watch and returns; once it
    /// has turned off, `enforceIfNeeded` falls through the gate and re-asserts
    /// the lock (no re-arm), so the poll naturally stops. This is what recovers
    /// the lock after leaving a password field despite the missing blur
    /// notification.
    private func performSecureInputWatch(generation: Int) {
        guard generation == secureWatchGeneration else { return }
        secureWatchPending = false
        enforceIfNeeded(reason: .revertedSwitch)
    }

    @discardableResult
    private func force(_ id: InputSourceID, reason: ActivationReason, from: InputSourceID?) -> Bool {
        let start = uptime()
        // Resolve the source we're leaving *before* the switch takes effect.
        let fromName = from.flatMap { provider.source(for: $0)?.localizedName ?? $0.rawValue }
        let ok = provider.select(id)
        settleUntil = uptime() + Self.suppressionWindow
        // Arm a bounded trailing re-check so a switch that silently didn't take
        // (a flaky CJKV select) or is immediately re-coerced (a secure field)
        // with no follow-up notification is still reconciled, instead of sitting
        // stuck off-target until the next unrelated event.
        scheduleReconcileCheck()
        guard ok else { return false }
        activationCount += 1
        let name = provider.source(for: id)?.localizedName ?? id.rawValue
        let durationMs = max(0, (uptime() - start) * 1000)
        onActivation?(
            ActivationEvent(
                timestamp: clock(),
                inputSource: id,
                inputSourceName: name,
                reason: reason,
                durationMs: durationMs,
                fromSourceName: fromName,
                triggeringBundleID: targetBundleID,
                ruleSource: targetRuleSource,
                matchedHost: targetMatchedHost
            )
        )
        return true
    }
}
