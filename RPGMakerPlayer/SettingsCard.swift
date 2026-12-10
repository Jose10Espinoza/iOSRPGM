import SwiftUI

/// Build 84: one shared card style for every card-based settings
/// screen — the app Settings (SettingsView) and the per-game Game
/// Settings (GameSettingsSheet). Build 82's cards used the same
/// dark grey as the screen background, with no edge and no
/// dividers between the rows inside a card, so each card read as
/// one grey blob — Jose's screenshot ("Gray on gray and no
/// separation it looks like one big blob per box"). The fix: a
/// near-black screen, clearly lighter cards with a visible border
/// and shadow, a divider between every row, and action rows that
/// look tappable. The Plugins screen uses a List (system dividers),
/// not this card layout, so it is unchanged.
enum SettingsCardStyle {
    /// Screen background: near-black in dark mode so the cards
    /// stand out; the system grouped background in light mode.
    static func screenBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .black : Color(.systemGroupedBackground)
    }

    /// Card fill: clearly lighter than the screen background in
    /// dark mode (#2C2C2E); white in light mode.
    static func fill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.173, green: 0.173, blue: 0.18) : .white
    }

    /// Card edge: a subtle border so the card is a distinct
    /// object with a visible outline.
    static func border(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }

    /// Divider between rows inside a card.
    static func divider(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.12)
    }

    /// Soft shadow under a card.
    static func shadow(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.5) : Color.black.opacity(0.12)
    }

    /// Pressed highlight for an action row.
    static func pressed(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }
}

/// The screen background behind a card-based settings screen.
/// Put it on the ScrollView (with `.scrollContentBackground(.hidden)`)
/// so the whole sheet is near-black, not just the card area.
struct SettingsScreenBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsCardStyle.screenBackground(for: colorScheme)
            .ignoresSafeArea()
    }
}

/// One settings card: a title, a one-line description of what the
/// card does, and the controls, in the shared style — lighter fill,
/// visible border, soft shadow. Put a `SettingsCardDivider`
/// between the rows inside.
struct SettingsCard<Content: View>: View {
    let title: String
    let description: String
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
        }
        .padding(14)
        .background(SettingsCardStyle.fill(for: colorScheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(SettingsCardStyle.border(for: colorScheme), lineWidth: 1))
        .shadow(color: SettingsCardStyle.shadow(for: colorScheme), radius: 8, y: 2)
    }
}

/// A thin divider between rows inside a settings card. No two
/// rows may touch without one.
struct SettingsCardDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(SettingsCardStyle.divider(for: colorScheme))
            .frame(height: 1)
    }
}

/// An action row that looks tappable: icon + label, a chevron at
/// the trailing edge, and a pressed highlight. Used for the cover
/// picker's From Files / From Gallery / From Game Folder / Default
/// rows — without one they read as plain grey text.
struct SettingsActionRow: View {
    let label: String
    let systemImage: String
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label(label, systemImage: systemImage)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SettingsActionButtonStyle())
        .disabled(disabled)
    }
}

private struct SettingsActionButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                configuration.isPressed ? SettingsCardStyle.pressed(for: colorScheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
    }
}
