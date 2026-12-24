import SwiftData
import SwiftUI
#if os(macOS)
import AppKit
#endif

enum SettingsTab: Int, CaseIterable {
    case general, services, discovery, data, shortcuts, about

    var label: String {
        switch self {
        case .general: "General"
        case .services: "Services"
        case .discovery: "Discovery"
        case .data: "Data"
        case .shortcuts: "Shortcuts"
        case .about: "About"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .services: "antenna.radiowaves.left.and.right"
        case .discovery: "safari"
        case .data: "externaldrive"
        case .shortcuts: "command"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var scheme
    @State private var selectedTab: SettingsTab = CloudSyncStatus.shared.retryRequested ? .services : .general

    var body: some View {
        // Native tab bar with an icon *and* label on every tab. The previous custom pill bar
        // showed labels only on the selected tab, which hid the other destinations behind icons
        // and made the preferences window read as custom chrome rather than a Mac Settings window.
        TabView(selection: $selectedTab) {
            settingsTab(.general) { GeneralSection() }
            settingsTab(.services) { ServicesSection() }
            settingsTab(.discovery) { DiscoverySettingsSection() }
            settingsTab(.data) { DataSection() }
            settingsTab(.shortcuts) { KeyboardShortcutsSection() }
            settingsTab(.about) { AboutSection() }
        }
        .background(AppTheme.Colors.background(for: scheme))
        .frame(
            minWidth: AppTheme.Layout.settingsMinimumWidth,
            idealWidth: AppTheme.Layout.settingsIdealWidth,
            maxWidth: AppTheme.Layout.settingsMaximumWidth,
            minHeight: 640,
            idealHeight: AppTheme.Layout.settingsIdealHeight
        )
        .onAppear {
            if let raw = UserDefaults.standard.string(forKey: "settings_open_tab"),
               let tab = SettingsTab(rawValue: Int(raw) ?? 0) {
                selectedTab = tab
                UserDefaults.standard.removeObject(forKey: "settings_open_tab")
            }
            Task {
                guard let aliases = UserDefaults.standard.string(forKey: "studio_aliases"),
                    !aliases.isEmpty
                else { return }
                StudioAliasManagerView.migrateLegacyAliases(
                    from: aliases, into: modelContext.container)
                await MainActor.run { UserDefaults.standard.removeObject(forKey: "studio_aliases") }
            }
        }
    }

    /// One preferences page. Scroll indicators use the system setting instead of being forced hidden.
    @ViewBuilder
    private func settingsTab<Content: View>(_ tab: SettingsTab, @ViewBuilder content: () -> Content) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .if(!AppThemeCoordinator.isReducingVisualEffects) {
                $0.transition(.opacity.combined(with: .scale(0.98)))
            }
            .padding(.horizontal, AppTheme.Spacing.xLarge)
            .padding(.vertical, AppTheme.Spacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .tabItem {
            Label(tab.label, systemImage: tab.icon)
        }
        .tag(tab)
    }
}
