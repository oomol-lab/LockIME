import AppKit
import LockIMEKit

extension NSImage {
    /// LockIME's own app icon, loaded robustly from the bundled `AppIcon.icns`
    /// (present whenever the asset-catalog app icon is compiled), falling back to
    /// the running application's icon. Avoids the generic placeholder that
    /// `NSApp.applicationIconImage` can return before LaunchServices registers
    /// the bundle (e.g. when launched directly rather than via Finder).
    @MainActor static var lockIMEAppIcon: NSImage {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            return icon
        }
        return NSApp.applicationIconImage ?? NSImage()
    }

    /// The app icon pre-masked to the icon-grid rounded rect, for AppKit
    /// surfaces that draw the image verbatim (NSAlert): the raw `.icns` art is
    /// full-bleed, and an unmasked blue square looks jarring there.
    @MainActor static var lockIMEAppIconRounded: NSImage {
        let base = lockIMEAppIcon
        let side: CGFloat = 256
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: side * 0.2237, yRadius: side * 0.2237).addClip()
            base.draw(in: rect)
            return true
        }
    }
}

/// Resolves a display name and icon for a bundle identifier, for the rules UI.
///
/// Every lookup is blocking work outside our process: a LaunchServices query,
/// reading the bundle's `Info.plist`, and an icon-services render of the app
/// icon. Any of them can stall (a slow or unreachable volume, a busy system
/// service), and doing them on the main thread for every row of every render
/// froze the whole app (issue #75). So views resolve through `refresh(_:)`:
///
/// - The lookup runs on `lookupQueue`, a small dedicated pool, never on the
///   main thread or Swift's cooperative pool, so stalled lookups can neither
///   freeze the UI nor starve other async work such as the picker's scan.
/// - Concurrent requests for one identity share a single in-flight lookup, so
///   a row recreated mid-lookup (search filtering, scrolling) adds no work.
/// - The cache is stale-while-revalidate: a row draws the last known value at
///   once, and every mount still refreshes it, so an app updated mid-session
///   shows its new name and icon the next time its row appears.
enum AppDisplay {
    /// The display name and icon of one rule identity.
    ///
    /// `@unchecked Sendable`: `NSImage` is not `Sendable`, but the image is
    /// created on the lookup thread, handed over once, and from then on only
    /// read (drawn) on the main thread; nothing ever mutates it.
    struct Resolved: @unchecked Sendable {
        let name: String
        let icon: NSImage?
        /// Whether LaunchServices knows an installed bundle for the identity.
        /// Only those results are cached: a not-yet-installed app or a process
        /// that isn't running yet should resolve properly once it appears.
        let isInstalled: Bool
    }

    /// Bounded so a hung volume ties up at most this many threads, while a
    /// single stuck lookup still leaves the other rows resolving.
    private static let lookupQueue = BlockingWorkQueue(name: "com.oomol.LockIME.app-display", width: 4)

    @MainActor private static var cache: [String: Resolved] = [:]
    @MainActor private static var inFlight: [String: Task<Resolved, Never>] = [:]

    /// The last known resolution, if any — a dictionary lookup, safe in `body`.
    @MainActor static func cached(_ bundleID: String) -> Resolved? {
        cache[bundleID]
    }

    /// Resolve `bundleID` off the main thread and update the cache. Callers
    /// for the same identity share one lookup, and cancelling a caller (a row
    /// that went away) never cancels the lookup another caller awaits.
    @MainActor static func refresh(_ bundleID: String) async -> Resolved {
        if let pending = inFlight[bundleID] { return await pending.value }
        let lookup = Task { @MainActor in
            let value = await lookupQueue.run { resolve(bundleID) }
            inFlight[bundleID] = nil
            if value.isInstalled {
                cache[bundleID] = value
            } else {
                cache[bundleID] = nil
            }
            return value
        }
        inFlight[bundleID] = lookup
        return await lookup.value
    }

    /// Synchronous display name, for callers that cannot await (the
    /// activation log records it at event time). Always resolved fresh, never
    /// from the UI cache, so a renamed app is logged under its current name.
    /// Name only: the icon render, the slowest lookup, never runs here.
    @MainActor static func name(for bundleID: String) -> String {
        resolveName(for: bundleID, appURL: appURL(for: bundleID))
    }

    /// The best name to show before resolution finishes: the bare executable
    /// name for a synthetic `process:` identity, else the identifier itself.
    static func placeholderName(for bundleID: String) -> String {
        ProcessIdentity.executableName(from: bundleID) ?? bundleID
    }

    private static func resolve(_ bundleID: String) -> Resolved {
        let url = appURL(for: bundleID)
        return Resolved(
            name: resolveName(for: bundleID, appURL: url),
            icon: resolveIcon(for: bundleID, appURL: url),
            isInstalled: url != nil
        )
    }

    private static func appURL(for bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    private static func resolveName(for bundleID: String, appURL url: URL?) -> String {
        guard let url else {
            // Not an installed `.app` — a bare-executable process (e.g.
            // Minecraft's `java`) still shows its live name while running; a
            // synthetic `process:<name>` identity that is NOT running falls
            // back to its bare executable name, not the raw prefixed ID.
            return runningApplication(for: bundleID)?.localizedName ?? placeholderName(for: bundleID)
        }
        let bundle = Bundle(url: url)
        return (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    private static func resolveIcon(for bundleID: String, appURL url: URL?) -> NSImage? {
        guard let url else { return runningApplication(for: bundleID)?.icon }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    private static func runningApplication(for bundleID: String) -> NSRunningApplication? {
        // `ruleIdentity` covers both real bundle IDs and the synthetic
        // `process:<name>` identities of bundle-less processes (`java`).
        NSWorkspace.shared.runningApplications.first { $0.ruleIdentity == bundleID }
    }
}
