import SwiftUI

struct KeyboardShortcutsSection: View {

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
            SettingsCard(color: .blue) {
                VStack(spacing: 0) {
                    shortcutRow(key: "1", modifiers: .command, label: "Home", showDivider: true)
                    shortcutRow(key: "2", modifiers: .command, label: "Discover", showDivider: true)
                    shortcutRow(key: "3", modifiers: .command, label: "Upcoming", showDivider: true)
                    shortcutRow(key: "4", modifiers: .command, label: "Library (All)", showDivider: true)
                    shortcutRow(key: "5", modifiers: .command, label: "Movies", showDivider: true)
                    shortcutRow(key: "6", modifiers: .command, label: "TV Shows", showDivider: true)
                    shortcutRow(key: "7", modifiers: .command, label: "Smart Hub", showDivider: true)
                    shortcutRow(key: "F", modifiers: .command, label: "Search", showDivider: true)
                    shortcutRow(key: .leftArrow, modifiers: .command, label: "Back / Close Collection", showDivider: true)
                    shortcutRow(key: .escape, modifiers: [], label: "Search: Clear Query, Then Exit + Restore View", showDivider: false)
                }
            }

            SettingsCard(color: .purple) {
                VStack(spacing: 0) {
                    shortcutRow(key: .space, modifiers: [], label: "Mark Watched / Toggle", showDivider: true)
                    shortcutRow(key: "W", modifiers: [], label: "Cycle Status", showDivider: true)
                    shortcutRow(key: "R", modifiers: .command, label: "Refresh Metadata", showDivider: true)
                    shortcutRow(key: .delete, modifiers: .command, label: "Delete from Library", showDivider: true)
                    shortcutRow(key: "S", modifiers: .command, label: "Share Card / Passport", showDivider: true)
                    shortcutRow(key: "L", modifiers: .command, label: "Add to Collection", showDivider: false)
                }
            }

            SettingsCard(color: .green) {
                VStack(spacing: 0) {
                    shortcutRow(key: "1", modifiers: [.command, .option], label: "All Types", showDivider: true)
                    shortcutRow(key: "2", modifiers: [.command, .option], label: "Movies Only", showDivider: true)
                    shortcutRow(key: "3", modifiers: [.command, .option], label: "TV Shows Only", showDivider: true)
                    shortcutRow(key: "4", modifiers: [.command, .option], label: "Cast & Crew", showDivider: false)
                }
            }

            SettingsCard(color: .teal) {
                VStack(spacing: 0) {
                    shortcutRow(key: "[", modifiers: .command, label: "Calendar: Previous Month", showDivider: true)
                    shortcutRow(key: "]", modifiers: .command, label: "Calendar: Next Month", showDivider: true)
                    shortcutRow(key: .escape, modifiers: [], label: "Calendar: Deselect Day (when search closed)", showDivider: false)
                }
            }

            SettingsCard(color: .orange) {
                VStack(spacing: 0) {
                    shortcutRow(key: ",", modifiers: .command, label: "Open Settings", showDivider: true)
                    shortcutRow(key: "Q", modifiers: .command, label: "Quit", showDivider: false)
                }
            }
        }
    }

    @ViewBuilder
    private func shortcutRow(
        key: KeyEquivalent,
        modifiers: EventModifiers,
        label: String,
        showDivider: Bool
    ) -> some View {
        SettingsRow(title: label, showDivider: showDivider) {
            ShortcutKeyBadge(key: key, modifiers: modifiers)
        }
    }
}

// MARK: - Key Badge

private struct ShortcutKeyBadge: View {
    let key: KeyEquivalent
    let modifiers: EventModifiers
    @Environment(\.colorScheme) var scheme

    var body: some View {
        HStack(spacing: AppTheme.Spacing.micro) {
            if modifiers.contains(.command) {
                keyPill("⌘")
            }
            if modifiers.contains(.option) {
                keyPill("⌥")
            }
            if modifiers.contains(.control) {
                keyPill("⌃")
            }
            if modifiers.contains(.shift) {
                keyPill("⇧")
            }
            keyPill(keyLabel)
        }
    }

    private var keyLabel: String {
        switch key {
        case .space: "Space"
        case .escape: "Esc"
        case .delete: "⌫"
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .upArrow: "↑"
        case .downArrow: "↓"
        case .return: "↵"
        case .tab: "⇥"
        default: key.character.uppercased()
        }
    }

    private func keyPill(_ text: String) -> some View {
        Text(text)
            .font(AppTheme.Font.caption)
            .foregroundStyle(.primary)
            .frame(minWidth: 20)
            .padding(.horizontal, AppTheme.Spacing.micro)
            .padding(.vertical, AppTheme.Spacing.micro)
            .background(
                RoundedRectangle(cornerRadius: AppTheme.Radius.micro, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.Radius.micro, style: .continuous)
                    .stroke(AppTheme.Colors.strokeDefault(for: scheme), lineWidth: 0.5)
            )
    }
}
