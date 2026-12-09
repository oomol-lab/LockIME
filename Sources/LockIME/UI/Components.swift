import AppKit
import LockIMEKit
import SwiftUI

/// The single Accessibility grant action, shared so it lives in exactly one
/// place (General's Accessibility section). Opens the Accessibility privacy pane
/// with the floating drag helper; the grant is detected by `AppState`, which
/// closes the helper and flips `accessibilityGranted` the instant access is
/// allowed (the system sends no notification).
struct GrantAccessibilityButton: View {
    @Environment(AppState.self) private var state
    @Environment(\.locale) private var locale

    var body: some View {
        Button {
            state.requestAccessibilityAccess(
                localeIdentifier: locale.identifier,
                suggestedAppURLs: [Bundle.main.bundleURL],
                sourceFrame: Self.clickSourceFrame()
            )
        } label: {
            Label("Grant Accessibility Access", systemImage: "arrow.right.circle.fill")
        }
    }

    /// Uses the click location so the helper panel flies out from the button.
    private static func clickSourceFrame() -> CGRect {
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x - 16, y: mouse.y - 16, width: 32, height: 32)
    }
}

/// A passive "Requires Accessibility" note for feature panes (App Rules, URL
/// Rules). It carries no grant button of its own — that lives only in General —
/// it just explains the dependency in its own words and routes there, so the
/// permission reads as one capability with a single grant, never a prompt
/// duplicated per feature.
struct AccessibilityRequiredNote: View {
    @Environment(AppState.self) private var state
    private let message: LocalizedStringKey

    init(_ message: LocalizedStringKey) { self.message = message }

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: "accessibility")
                .foregroundStyle(.secondary)
            Text(message)
                .font(DS.Font.sectionFooter)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.sm)
            Button("Set Up in Permissions…") {
                state.settingsTab = .permissions
            }
            .buttonStyle(.link)
        }
        .padding(.vertical, DS.Spacing.xxs)
    }
}

/// A standard app row — icon + display name + bundle identifier — shared by the
/// App Rules pane and the app picker so both read with identical rhythm.
///
/// The icon (and the name, unless one is passed in) resolves off the main
/// thread through `AppDisplay`'s session cache (issue #75): a row first draws
/// from the cache or a placeholder and fills in when the lookup lands, so a
/// stalled LaunchServices / icon-services call can never freeze the UI, and a
/// long lazy `List` only resolves the rows actually on screen.
struct AppRowLabel: View {
    let bundleID: String
    /// Optional pre-resolved display name (e.g. from `InstalledApp`), avoiding a
    /// second workspace lookup.
    var name: String?
    var iconSize: CGFloat = DS.Size.rowIcon

    @State private var resolved: AppDisplay.Resolved?
    @State private var resolvedID: String?

    init(bundleID: String, name: String? = nil, iconSize: CGFloat = DS.Size.rowIcon) {
        self.bundleID = bundleID
        self.name = name
        self.iconSize = iconSize
    }

    /// The freshest resolution: this row's own lookup, else the shared cache.
    /// `resolved` is checked against `bundleID` because a reused row keeps its
    /// `@State` while `.task(id:)` re-resolves for the new identity.
    private var current: AppDisplay.Resolved? {
        if let resolved, resolvedID == bundleID { return resolved }
        return AppDisplay.cached(bundleID)
    }

    var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            iconView
                .frame(width: iconSize, height: iconSize)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(name ?? current?.name ?? AppDisplay.placeholderName(for: bundleID))
                    .font(DS.Font.rowTitle)
                Text(bundleID)
                    .font(DS.Font.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: bundleID) {
            let id = bundleID
            let value = await AppDisplay.resolved(for: id)
            guard !Task.isCancelled else { return }
            resolved = value
            resolvedID = id
        }
    }

    @ViewBuilder
    private var iconView: some View {
        if let nsImage = current?.icon {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
        } else {
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .fill(.quaternary)
                .overlay(
                    Image(systemName: "app.dashed")
                        .foregroundStyle(.secondary)
                )
        }
    }
}

/// A grouped-`Form` section footer with the standard footnote/secondary styling,
/// replacing the repeated `Text(...).font(.footnote).foregroundStyle(.secondary)`.
struct SectionFooter: View {
    private let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(DS.Font.sectionFooter)
            .foregroundStyle(.secondary)
    }
}
