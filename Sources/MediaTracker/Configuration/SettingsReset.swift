import Foundation

enum SettingsReset {
    /// Resets only catalogued preferences. Migration markers, caches, sync
    /// watermarks, and the library are deliberately untouched.
    static func preferences() {
        PreferenceStore.shared.resetPreferences()
    }

    /// Preserves the app's existing reset behavior: preferences and credentials
    /// are cleared, while library data and sync history remain intact.
    @MainActor
    static func preferencesAndCredentials() {
        preferences()
        Secrets.clearAll()
        AppLockService.shared.isEnabled = false
    }
}
