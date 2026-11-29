import XCTest
@testable import MediaTracker

final class ConfigurationTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for suite in suiteNames {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "MediaTracker.ConfigurationTests.\(UUID().uuidString)"
        suiteNames.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    func testRegisteredDefaultsPreserveFalseZeroAndUnsetSemantics() {
        let defaults = makeDefaults()
        let store = PreferenceStore(defaults: defaults)

        XCTAssertEqual(store.double(AppPreference.backgroundIntensity), 1.0)
        XCTAssertTrue(store.bool(AppPreference.notificationsEnabled))
        XCTAssertEqual(store.int(AppPreference.themePreference), 0)
        XCTAssertEqual(store.double(AppPreference.notificationTime), 9 * 3600)

        store.set(false, for: AppPreference.notificationsEnabled)
        store.set(0, for: AppPreference.themePreference)
        store.set(0, for: AppPreference.notificationTime)

        XCTAssertFalse(store.bool(AppPreference.notificationsEnabled))
        XCTAssertEqual(store.int(AppPreference.themePreference), 0)
        XCTAssertEqual(store.double(AppPreference.notificationTime), 0)
    }

    func testResetRestoresCataloguedPreferencesWithoutTouchingOperationalState() {
        let defaults = makeDefaults()
        let store = PreferenceStore(defaults: defaults)

        store.set(false, for: AppPreference.hapticsEnabled)
        store.set(0.2, for: AppPreference.backgroundIntensity)
        defaults.set("v1", forKey: UserDefaultsKeys.genreDeconstructionV1.rawValue)
        defaults.set("2026-11-28T00:00:00Z", forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)
        defaults.set("legacy-secret-alias", forKey: UserDefaultsKeys.tmdbAPIKey.rawValue)

        store.resetPreferences()

        XCTAssertTrue(store.bool(AppPreference.hapticsEnabled))
        XCTAssertEqual(store.double(AppPreference.backgroundIntensity), 1.0)
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.genreDeconstructionV1.rawValue), "v1")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue), "2026-11-28T00:00:00Z")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.tmdbAPIKey.rawValue), "legacy-secret-alias")
    }

    func testPreferenceCatalogHasUniqueKeysAndExcludesCredentials() {
        let rawKeys = AppPreference.all.map(\.rawValue)
        XCTAssertEqual(Set(rawKeys).count, rawKeys.count)
        XCTAssertFalse(rawKeys.contains(UserDefaultsKeys.tmdbAPIKey.rawValue))
        XCTAssertFalse(rawKeys.contains(UserDefaultsKeys.cloudSyncKey.rawValue))
        XCTAssertFalse(rawKeys.contains(UserDefaultsKeys.cloudSyncAnonKey.rawValue))
        XCTAssertFalse(rawKeys.contains(UserDefaultsKeys.cloudSyncWatermark.rawValue))
    }

    func testDeveloperFeatureFlagsUseBuildDefaultsAndExplicitOverrides() {
        let debug = AppConfiguration(buildContext: .debug)
        let release = AppConfiguration(buildContext: .release)
        let tests = AppConfiguration(buildContext: .tests)

        XCTAssertTrue(debug.isEnabled(.libraryQueryDiagnostics))
        XCTAssertFalse(release.isEnabled(.libraryQueryDiagnostics))
        XCTAssertFalse(tests.isEnabled(.libraryQueryDiagnostics))
        let overridden = AppConfiguration(
            buildContext: .release,
            featureOverrides: [.libraryQueryDiagnostics: true]
        )
        XCTAssertTrue(overridden.isEnabled(.libraryQueryDiagnostics))
    }
}
