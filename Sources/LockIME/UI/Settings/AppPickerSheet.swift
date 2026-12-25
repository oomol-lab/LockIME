import AppKit
import LockIMEKit
import SwiftUI

/// A searchable list of installed apps for adding a per-app rule.
struct AppPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSelect: (InstalledApp) -> Void

    @State private var apps: [InstalledApp] = []
    @State private var isLoading = true
    @State private var query = ""
    @State private var manualBundleID = ""

    private var filtered: [InstalledApp] {
        guard !query.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Choose an App")
                    .font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(DS.Spacing.xl)

            Divider()

            searchField

            Divider()

            Group {
                if isLoading {
                    ContentUnavailableView {
                        Label("Loading apps…", systemImage: "hourglass")
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    // One flat, name-sorted list. Bare-executable processes
                    // (e.g. Minecraft's `java`, discoverable only while
                    // running) are deliberately NOT split into their own
                    // section: how a program is packaged is an implementation
                    // detail, and a "process" heading would only raise
                    // questions the picker can't answer.
                    List(filtered) { row($0) }
                }
            }
            // Greedy on purpose: a `List` fills the remaining height by itself,
            // but the empty/no-results `ContentUnavailableView`s size to their
            // content — without this the whole VStack falls short of the fixed
            // sheet frame and gets centered, "collapsing" the header and the
            // bundle-ID row toward the middle.
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Escape hatch for apps the scan can't discover — most notably a
            // process that isn't running right now, or one launched from a bare
            // executable (e.g. Minecraft's `java`, which does appear above, but
            // only while the game is running).
            HStack(spacing: DS.Spacing.md) {
                TextField("Bundle ID", text: $manualBundleID)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addManualBundleID)
                Button("Add") { addManualBundleID() }
                    .disabled(trimmedManualBundleID.isEmpty)
            }
            .padding(DS.Spacing.xl)
            .help("Add an app that isn't in the list by its bundle identifier.")
        }
        .frame(width: DS.Window.pickerWidth, height: DS.Window.pickerHeight)
        .overlayScrollers()
        .task {
            // Off the main thread (issue #75): the scan is blocking file and
            // LaunchServices I/O that can stall, and on the main actor a stall
            // froze the whole app with this sheet up. Icons are not resolved
            // here; each row resolves its own lazily (`AppRowLabel`), so only
            // the visible rows cost anything.
            let scanned = await InstalledAppsLoader.load()
            guard !Task.isCancelled else { return }
            apps = scanned
            isLoading = false
        }
    }

    /// A plain in-content field, not `.searchable` (issue #81). `.searchable`
    /// puts an `NSSearchField` in the sheet's toolbar. On macOS 15, having that
    /// field and the bundle-ID field below in one sheet makes AppKit throw while
    /// the sheet opens; the reported stack points at the two taking first
    /// responder from each other. `NSApplication` swallows the exception, so the
    /// sheet never appears but still blocks the settings window. For the same
    /// reason, don't move focus from code while the sheet opens.
    private var searchField: some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search", text: $query)
                .textFieldStyle(.roundedBorder)
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.lg)
    }

    private func row(_ app: InstalledApp) -> some View {
        Button {
            onSelect(app)
            dismiss()
        } label: {
            AppRowLabel(bundleID: app.bundleID, name: app.name, iconSize: DS.Size.pickerIcon)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// The typed identity with surrounding whitespace stripped; empty (the Add
    /// button stays disabled) when blank or containing internal whitespace — a
    /// bundle ID never has any, so this catches an accidental app *name* early.
    /// A synthetic `process:` identity is exempt from the internal-whitespace
    /// guard: its executable name may legitimately contain spaces, and this
    /// field is the only way to re-enter one while its process isn't running.
    private var trimmedManualBundleID: String {
        let trimmed = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if ProcessIdentity.isSynthetic(trimmed) { return trimmed }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return "" }
        return trimmed
    }

    /// Commit the manually typed bundle ID as if a list row had been picked. The
    /// rule keys on the bundle ID alone, so a placeholder name/path is fine —
    /// `AppRowLabel` re-resolves the display name live (falling back to the
    /// running app, then the raw ID).
    private func addManualBundleID() {
        let id = trimmedManualBundleID
        guard !id.isEmpty else { return }
        onSelect(InstalledApp(bundleID: id, name: id, path: ""))
        dismiss()
    }
}

/// Runs `InstalledAppsScanner.scan()` for the picker on its own thread, one
/// scan at a time. A scan cannot be interrupted mid-call, so instead of being
/// cancelled with a dismissed sheet it is shared: reopening the picker while a
/// slow scan is still running awaits that scan instead of starting a second,
/// overlapping one.
@MainActor
private enum InstalledAppsLoader {
    /// Its own lane, apart from row lookups, so stalled icon lookups can never
    /// keep the scan queued behind them.
    private static let queue = BlockingWorkQueue(name: "com.oomol.LockIME.app-scan", width: 1)
    private static let scans = SharedLookup<String, [InstalledApp]>()

    static func load() async -> [InstalledApp] {
        await scans.value(for: "installed-apps") {
            await queue.run { InstalledAppsScanner.scan() }
        }
    }
}
