import Foundation

/// Integration facade tying together the input-source provider, the lock state
/// machine, the change observer, and the frontmost-app monitor. Driven entirely
/// by a `LockConfiguration`; the testable logic lives in `LockController` and
/// `RuleResolver`.
@MainActor
public final class LockEngine {
    private let provider: any InputSourceProviding
    private let controller: LockController
    private let observer: InputSourceChangeObserver
    private let enabledSourcesObserver: InputSourceChangeObserver
    private let appMonitor: any FrontmostAppMonitoring
    private let floatingAppMonitor: any FloatingAppMonitoring
    private let addressBarMonitor: any AddressBarFocusMonitoring
    private let urlProvider: (any BrowserURLProviding)?
    private var urlPollTask: Task<Void, Never>?
    private var urlPollPacer = URLPollPacer()
    private let uptime: @MainActor () -> TimeInterval

    /// Fired after every successful forced switch.
    public var onActivation: (@MainActor (ActivationEvent) -> Void)?
    /// Fired whenever the displayed current-source name may have changed.
    public var onCurrentSourceChange: (@MainActor (String) -> Void)?
    /// Fired when the frontmost app changes.
    public var onFrontmostChange: (@MainActor (String?) -> Void)?
    /// Fired when the system's enabled input sources change (e.g. the user adds
    /// or removes one in System Settings), with the refreshed selectable list.
    public var onSelectableSourcesChange: (@MainActor ([InputSource]) -> Void)?

    private var config: LockConfiguration = .default
    private var frontmostBundleID: String?
    /// The launcher overlay (Spotlight, Raycast, …) currently holding keyboard
    /// focus, if any. It shadows `frontmostBundleID` for rule resolution because
    /// macOS leaves the frontmost app unchanged while an overlay is up.
    private var launcherBundleID: String?
    /// Whether the frontmost browser's address bar currently holds keyboard
    /// focus. Reset to `false` on any frontmost/launcher change (a new context
    /// hasn't proven the address bar is focused yet) and re-driven by the
    /// address-bar monitor's events.
    private var addressBarFocused = false

    /// Identity of the one-shot switch rule currently in effect, so the engine
    /// fires a `.switchOnce` resolution only on a *genuine transition into* the
    /// rule — never again on a re-activation, a URL poll over the same matched
    /// pattern, or a config edit while the user is still in that rule.
    private struct SwitchKey: Equatable {
        let ruleSource: RuleSource
        /// The frontmost/launcher bundle for an app rule, or the matched host
        /// *pattern* for a URL rule (so a single wildcard rule fires once across
        /// all its subdomains, matching how a lock treats the whole pattern).
        let context: String?
        let sourceID: InputSourceID
    }

    /// In-memory only (never persisted): a fresh process re-fires the one-shot on
    /// the first enable, which is the intended "switch me on engage" behavior.
    private var lastSwitchKey: SwitchKey?

    /// The one-shot memory for a launcher overlay's *own* switch rule, kept
    /// separate from `lastSwitchKey` so a launcher excursion never clobbers the
    /// frontmost app's switch memory. Without this, focusing a launcher whose own
    /// rule is `.switched` would overwrite `lastSwitchKey`, and dismissing it
    /// would re-fire the frontmost app's one-shot — re-yanking a user who had
    /// switched away. Cleared whenever no launcher is up, so each excursion is a
    /// fresh re-entry. (The `.lock`/`.ignore` arms avoid this by simply not
    /// touching `lastSwitchKey` while a launcher is up.)
    private var lastLauncherSwitchKey: SwitchKey?
    /// The one-shot rule whose switch was fired last, in either slot — the only
    /// one that can still have a confirmation pending in the controller. A
    /// resolution to any *other* one-shot rule ends that context even when the
    /// other rule is deduplicated and fires nothing (see `reevaluate`).
    private var lastFiredSwitchKey: SwitchKey?

    /// The app rules should resolve against right now: the focused launcher
    /// overlay when one is up, otherwise the `NSWorkspace` frontmost app. The
    /// launcher is the focused *process*; the identity its rule keys on can
    /// differ (macOS 27's Siri AI hosting the Spotlight panel resolves the
    /// Spotlight rule — unless Siri AI is itself frontmost, i.e. its regular
    /// chat window is up), which `LauncherOverlayCatalog.ruleIdentity` decides.
    private var effectiveBundleID: String? {
        guard let launcherBundleID else { return frontmostBundleID }
        return LauncherOverlayCatalog.ruleIdentity(
            forLauncher: launcherBundleID,
            frontmostBundleID: frontmostBundleID
        )
    }

    public var activationCount: Int { controller.activationCount }

    public init(
        provider: (any InputSourceProviding)? = nil,
        appMonitor: (any FrontmostAppMonitoring)? = nil,
        floatingAppMonitor: (any FloatingAppMonitoring)? = nil,
        addressBarMonitor: (any AddressBarFocusMonitoring)? = nil,
        urlProvider: (any BrowserURLProviding)? = nil,
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isSecureInputEnabled: @escaping @MainActor () -> Bool = LockController.defaultIsSecureInputEnabled,
        scheduler: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = LockController.defaultScheduler
    ) {
        let provider = provider ?? TISInputSourceProvider()
        self.provider = provider
        self.controller = LockController(
            provider: provider,
            isSecureInputEnabled: isSecureInputEnabled,
            scheduler: scheduler
        )
        self.observer = InputSourceChangeObserver()
        self.enabledSourcesObserver = InputSourceChangeObserver(.enabledSourcesChanged)
        self.appMonitor = appMonitor ?? AppActivationMonitor()
        self.floatingAppMonitor = floatingAppMonitor ?? FloatingAppMonitor()
        self.addressBarMonitor = addressBarMonitor ?? AddressBarFocusMonitor()
        self.urlProvider = urlProvider
        self.uptime = uptime
        self.controller.onActivation = { [weak self] event in
            self?.onActivation?(event)
        }
    }

    public func start() {
        frontmostBundleID = appMonitor.currentBundleID()
        observer.start { [weak self] in self?.handleSourceChange() }
        enabledSourcesObserver.start { [weak self] in self?.handleEnabledSourcesChange() }
        appMonitor.start { [weak self] id in self?.handleFrontmostChange(id) }
        floatingAppMonitor.start { [weak self] id in self?.handleLauncherChange(id) }
        addressBarMonitor.start { [weak self] focused in self?.handleAddressBarFocusChange(focused) }
        updateAddressBarMonitoring()
        notifyCurrent()
    }

    public func stop() {
        observer.stop()
        enabledSourcesObserver.stop()
        appMonitor.stop()
        floatingAppMonitor.stop()
        addressBarMonitor.stop()
        urlPollTask?.cancel()
        urlPollTask = nil
    }

    /// Re-attempt launcher-overlay observer attachment. macOS doesn't notify us
    /// when Accessibility is granted, so the app calls this once it detects the
    /// grant — only then can the overlay observers attach.
    public func accessibilityDidChange() {
        floatingAppMonitor.refresh()
        addressBarMonitor.refresh()
    }

    /// Apply a configuration: update rules/default, set master enable, and
    /// re-resolve + enforce the appropriate target for the frontmost app.
    ///
    /// `reason` attributes the enforcing force to its cause — a config edit
    /// (`.configChanged`, the default), turning the master toggle on
    /// (`.lockEngaged`), or the launch/restore apply (`.startupApplied`). It
    /// flows into both the target re-resolution and the enable-time enforce,
    /// since whichever fires is the one that emits the activation event.
    public func apply(_ config: LockConfiguration, reason: ActivationReason = .configChanged) {
        self.config = config
        // Thread the secure-input policy to the controller BEFORE any enforce
        // this apply may trigger (reevaluate / setEnabled below both can force),
        // so the very first enforcement already honors the current policy.
        controller.setSecureInputPolicy(revertsInSecureInput: config.revertsInSecureInput)
        // The single "Enable LockIME" switch gates everything — continuous
        // locking and one-shot switching alike. Whether anything is actually
        // *pinned* is the rules' business: a global default of "None" with only
        // switch rules pins nothing (the pure per-context switcher setup).
        // Order matters so turning the app off is side-effect free. When
        // enabling (or re-applying while enabled), set the target first, then
        // enforce. Otherwise stop enforcing *first* — else reevaluate could force
        // one last switch under the still-engaged lock before it turns off (e.g.
        // the source has drifted off target and the revert is pending).
        if config.isEnabled {
            reevaluate(reason: reason)                       // set lock target + fire switch
            controller.setEnabled(true, reason: reason)      // then enforce on engage
        } else {
            controller.setEnabled(false, reason: reason)     // stop enforcing first
            reevaluate(reason: reason)                       // cache lock target only
        }
        updateURLPolling()
        updateAddressBarMonitoring()
        notifyCurrent()
    }

    public func selectableSources() -> [InputSource] { provider.selectableSources() }

    public func currentSourceID() -> InputSourceID? { provider.currentSourceID() }

    /// Perform a transient one-shot switch to `id` for an external API command,
    /// without installing a standing lock. An active continuous lock targeting a
    /// different source will revert it (see `LockController.commandSwitch`).
    public func switchSourceOnce(_ id: InputSourceID) { controller.commandSwitch(id) }

    public func currentSourceName() -> String {
        guard let id = provider.currentSourceID() else { return "—" }
        return provider.source(for: id)?.localizedName ?? id.rawValue
    }

    // MARK: - Internal event handling

    private func handleSourceChange() {
        controller.selectedSourceDidChange()
        notifyCurrent()
    }

    private func handleEnabledSourcesChange() {
        onSelectableSourcesChange?(provider.selectableSources())
    }

    private func handleFrontmostChange(_ bundleID: String?) {
        frontmostBundleID = bundleID
        // A normal app activating means no launcher overlay is up (overlays
        // never raise an activation), so clear any stale launcher attribution.
        launcherBundleID = nil
        // A new frontmost app hasn't proven its address bar is focused; the
        // monitor will re-assert focus if the new browser's bar is active.
        addressBarFocused = false
        onFrontmostChange?(effectiveBundleID)
        reevaluate(reason: .appActivated)
        updateURLPolling()
        updateAddressBarMonitoring()
        notifyCurrent()
    }

    /// A launcher overlay (Spotlight, Raycast, …) took or released keyboard
    /// focus. While it holds focus, rules resolve against *it* rather than the
    /// unchanged frontmost app; `nil` reverts to the frontmost app.
    private func handleLauncherChange(_ bundleID: String?) {
        // A report that changes nothing is not a transition. The monitor re-reads
        // focus on more than the open/close events (a launcher's regular window
        // deactivating, the panel resizing as it closes), and such a re-read can
        // land *after* the frontmost change already cleared the attribution.
        // Treating it as a dismissal would reset `addressBarFocused` and drop an
        // address-bar focus the browser monitor has just reported (and, being
        // de-duplicated, will not repeat).
        guard bundleID != launcherBundleID else { return }
        launcherBundleID = bundleID
        // A launcher overlay shadows the browser, so the address bar isn't the
        // keyboard focus any more; clear it and re-arm monitoring against the
        // effective app (the overlay isn't a browser, so it suspends).
        addressBarFocused = false
        onFrontmostChange?(effectiveBundleID)
        reevaluate(reason: bundleID != nil ? .launcherFocused : .launcherDismissed)
        updateURLPolling()
        updateAddressBarMonitoring()
        notifyCurrent()
    }

    /// A browser's address bar gained or lost keyboard focus. While it holds
    /// focus, the address-bar rule resolves (unless an explicit URL rule wins);
    /// losing focus re-resolves to the app/URL/default rule. There is no
    /// "restore the previous source" step — a one-shot switch simply releases,
    /// and a continuous lock falls back to whatever the standing rules say.
    private func handleAddressBarFocusChange(_ focused: Bool) {
        guard addressBarFocused != focused else { return }
        addressBarFocused = focused
        reevaluate(reason: focused ? .addressBarFocused : .addressBarBlurred)
        notifyCurrent()
    }

    private func reevaluate(reason: ActivationReason) {
        // A launcher excursion uses its own one-shot slot; clear it whenever no
        // launcher is up so the next excursion is a fresh re-entry and the
        // frontmost slot below is the only memory consulted for the real app.
        if launcherBundleID == nil { lastLauncherSwitchKey = nil }

        let urlMatch = enhancedURLMatch()
        switch RuleResolver.resolve(
            config: config,
            frontmostBundleID: effectiveBundleID,
            urlMatch: urlMatch.map { (id: $0.id, action: $0.action) },
            addressBarFocused: addressBarFocused
        ) {
        case .lock(let id, let ruleSource):
            controller.setTarget(
                id,
                reason: effectiveReason(for: reason, ruleSource: ruleSource),
                bundleID: effectiveBundleID,
                ruleSource: ruleSource,
                matchedHost: ruleSource == .urlRule ? urlMatch?.pattern : nil
            )
            // Re-arm the one-shot for a genuine frontmost/URL state — but NOT for a
            // launcher overlay shadowing the app (see the `.switchOnce` arm).
            if launcherBundleID == nil { lastSwitchKey = nil }
        case .switchOnce(let id, let ruleSource):
            // A one-shot switch never holds the lock: clear any standing target
            // from a prior lock rule first, unconditionally.
            controller.setTarget(nil)
            let context = ruleSource == .urlRule ? urlMatch?.pattern : effectiveBundleID
            let key = SwitchKey(ruleSource: ruleSource, context: context, sourceID: id)
            // Resolving to a one-shot rule other than the one fired last ends
            // that rule's context. If this rule fires, its own switch supersedes
            // the pending confirmation anyway; the case that needs saying is a
            // *consumed* rule (focus returning to an app from a launcher), which
            // fires nothing and would otherwise let the launcher's retry land in
            // the app. A re-resolution of the same rule keeps the confirmation.
            if key != lastFiredSwitchKey { controller.oneShotContextDidEnd() }
            // Dedup against the launcher slot during an excursion, the frontmost
            // slot otherwise — so a launcher's own `.switched` rule firing while it
            // shadows the app never overwrites the app's memory and re-yanks the
            // user on dismiss.
            if launcherBundleID != nil {
                fireSwitchOnceIfNeeded(id, ruleSource: ruleSource, reason: reason, context: context, slot: &lastLauncherSwitchKey, key: key)
            } else {
                fireSwitchOnceIfNeeded(id, ruleSource: ruleSource, reason: reason, context: context, slot: &lastSwitchKey, key: key)
            }
        case .ignore, .noTarget:
            controller.setTarget(nil)
            // Nothing is managed here, so a one-shot fired by the rule we just
            // left must not be retried into this context.
            controller.oneShotContextDidEnd()
            // Re-arm only on a genuine state, never on a launcher excursion: a
            // Spotlight/Raycast overlay (handleLauncherChange sets launcherBundleID
            // before this runs) over an already-switched app resolves here, and
            // resetting the key would re-yank the user back to the switch target
            // on dismiss. Preserving it makes the return a no-op (key unchanged).
            if launcherBundleID == nil { lastSwitchKey = nil }
        }
    }

    /// Fire the one-shot switch exactly once per genuine transition, tracked in
    /// `slot`. A disabled config nils the slot (so a later enable re-enters and
    /// fires — the OFF→ON escape hatch); a matching key is a no-op (already
    /// switched: a re-activation, a same-pattern poll, or a config edit).
    private func fireSwitchOnceIfNeeded(
        _ id: InputSourceID,
        ruleSource: RuleSource,
        reason: ActivationReason,
        context: String?,
        slot: inout SwitchKey?,
        key: SwitchKey
    ) {
        if !config.isEnabled {
            slot = nil
        } else if key != slot {
            // The source must be readable to switch; if it can't be resolved yet
            // (a transient TIS failure), do NOT consume the key — leave the
            // one-shot eligible for the next reevaluation rather than marking it
            // fired when it never ran. When the source *is* known but already
            // equals the target, `switchOnce` no-ops and we still consume the key
            // (the one-shot is satisfied, and re-arming would re-yank a user who
            // later switches away from an app they entered already on target).
            guard provider.currentSourceID() != nil else { return }
            controller.switchOnce(
                id,
                reason: effectiveReason(for: reason, ruleSource: ruleSource),
                bundleID: effectiveBundleID,
                ruleSource: ruleSource,
                matchedHost: ruleSource == .urlRule ? context : nil
            )
            slot = key
            lastFiredSwitchKey = key
        }
    }

    /// The reason to attribute the resulting forced switch to. A URL match
    /// outranks a *trigger* reason (app switch, launcher, poll) — the URL is the
    /// why, so log `.urlMatched`. But an apply-driven reason (lock engaged /
    /// settings changed / startup restore) is the why itself; keep it, with the
    /// URL provenance carried by `ruleSource`. Shared by the lock and switch arms.
    private func effectiveReason(for reason: ActivationReason, ruleSource: RuleSource) -> ActivationReason {
        switch reason {
        case .startupApplied, .lockEngaged, .configChanged:
            return reason
        default:
            return ruleSource == .urlRule ? .urlMatched : reason
        }
    }

    /// The targeted source, matched rule pattern, and action from a URL rule,
    /// when enhanced mode is on and the current page matches one. The whole URL
    /// is passed to the matcher so `urlRegex` rules can see path/query/fragment;
    /// the returned `pattern` is the matched rule's own pattern (a stable per-rule
    /// key for the one-shot dedup and the "why" shown in the activation log).
    private func enhancedURLMatch() -> (id: InputSourceID, pattern: String, action: RuleAction)? {
        guard config.enhancedModeEnabled, let urlProvider, !config.urlRules.isEmpty else { return nil }
        let readStart = uptime()
        let urlString = urlProvider.currentURL(forBundleID: effectiveBundleID) ?? ""
        urlPollPacer.didRead(start: readStart, end: uptime())
        guard let rule = URLMatcher.matchedRule(urlString: urlString, rules: config.urlRules)
        else { return nil }
        return (rule.lockedSourceID, rule.hostPattern, rule.action)
    }

    /// Poll the URL only while a browser is frontmost and enhanced mode is on,
    /// so in-page navigation re-resolves the rule without a global event tap. A
    /// launcher overlay over a browser suspends the poll (its bundle isn't a
    /// browser), and dismissing it resumes it. `URLPollPacer` spaces out
    /// reads that turn out to be expensive.
    private func updateURLPolling() {
        urlPollTask?.cancel()
        urlPollTask = nil
        // The master switch gates observation too: while LockIME is off it
        // must stop reading browser URLs, not just refrain from acting on them.
        guard config.isEnabled, config.enhancedModeEnabled, urlProvider != nil, !config.urlRules.isEmpty,
              BrowserBundleIDs.isBrowser(effectiveBundleID)
        else { return }
        urlPollTask = Task { @MainActor [weak self] in
            var delay = URLPollPacer.interval
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(URLPollPacer.tolerance))
                if Task.isCancelled { break }
                guard let self else { break }
                delay = self.pollURL()
            }
        }
    }

    /// One poll tick. Returns the delay until the next: the usual interval, or
    /// less when an expensive read's backoff runs out before that.
    func pollURL() -> TimeInterval {
        let backoff = urlPollPacer.backoffRemaining(at: uptime())
        guard backoff == 0 else { return min(backoff, URLPollPacer.interval) }
        // reevaluate() upgrades the reason to .urlMatched when a URL rule
        // actually matches; otherwise this is a periodic re-check of the
        // app/default rule, not an app switch.
        reevaluate(reason: .urlPolled)
        return URLPollPacer.interval
    }

    /// Observe the frontmost browser's address-bar focus only while the feature
    /// is on, a target is set, and a browser is frontmost — so the AX observer
    /// attaches to exactly the browser the user is in, and detaches otherwise. A
    /// launcher overlay over a browser suspends it (the overlay isn't a browser).
    private func updateAddressBarMonitoring() {
        // Gated on the master switch for the same reason as updateURLPolling():
        // disabled means no AX observation at all, not just no action.
        let shouldObserve = config.isEnabled
            && config.addressBarFocusEnabled
            && config.addressBarSourceID != nil
            && BrowserBundleIDs.isBrowser(effectiveBundleID)
        addressBarMonitor.observe(bundleID: shouldObserve ? effectiveBundleID : nil)
    }

    private func notifyCurrent() {
        onCurrentSourceChange?(currentSourceName())
    }
}
