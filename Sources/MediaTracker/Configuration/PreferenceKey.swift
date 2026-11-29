import Foundation

struct BoolPreferenceKey: Sendable {
    let rawValue: String
    let defaultValue: Bool

    init(_ rawValue: String, default defaultValue: Bool) {
        self.rawValue = rawValue
        self.defaultValue = defaultValue
    }
}

struct IntPreferenceKey: Sendable {
    let rawValue: String
    let defaultValue: Int

    init(_ rawValue: String, default defaultValue: Int) {
        self.rawValue = rawValue
        self.defaultValue = defaultValue
    }
}

struct DoublePreferenceKey: Sendable {
    let rawValue: String
    let defaultValue: Double

    init(_ rawValue: String, default defaultValue: Double) {
        self.rawValue = rawValue
        self.defaultValue = defaultValue
    }
}

struct StringPreferenceKey: Sendable {
    let rawValue: String
    let defaultValue: String

    init(_ rawValue: String, default defaultValue: String) {
        self.rawValue = rawValue
        self.defaultValue = defaultValue
    }
}

enum PreferenceValue: Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    var object: Any {
        switch self {
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        }
    }
}

struct AnyPreferenceKey: Sendable {
    let rawValue: String
    let defaultValue: PreferenceValue
}

extension BoolPreferenceKey {
    var erased: AnyPreferenceKey { .init(rawValue: rawValue, defaultValue: .bool(defaultValue)) }
}

extension IntPreferenceKey {
    var erased: AnyPreferenceKey { .init(rawValue: rawValue, defaultValue: .int(defaultValue)) }
}

extension DoublePreferenceKey {
    var erased: AnyPreferenceKey { .init(rawValue: rawValue, defaultValue: .double(defaultValue)) }
}

extension StringPreferenceKey {
    var erased: AnyPreferenceKey { .init(rawValue: rawValue, defaultValue: .string(defaultValue)) }
}

/// The single catalog of user-facing preferences. Migration markers, cache state,
/// sync watermarks, launch payloads, and credentials intentionally do not live here.
enum AppPreference {
    static let themePreference = IntPreferenceKey(UserDefaultsKeys.themePreference.rawValue, default: 0)
    static let themePreset = IntPreferenceKey(UserDefaultsKeys.themePreset.rawValue, default: 0)
    static let backgroundIntensity = DoublePreferenceKey(UserDefaultsKeys.backgroundIntensity.rawValue, default: 1.0)
    static let useTitleLogos = BoolPreferenceKey(UserDefaultsKeys.useTitleLogos.rawValue, default: true)
    static let reduceVisualEffects = BoolPreferenceKey(UserDefaultsKeys.reduceVisualEffects.rawValue, default: false)

    static let hapticsEnabled = BoolPreferenceKey(UserDefaultsKeys.hapticsEnabled.rawValue, default: true)
    static let audioEnabled = BoolPreferenceKey(UserDefaultsKeys.audioEnabled.rawValue, default: true)
    static let preventSleepMode = BoolPreferenceKey(UserDefaultsKeys.preventSleepMode.rawValue, default: false)
    static let skipStartupTasks = BoolPreferenceKey(UserDefaultsKeys.skipStartupTasks.rawValue, default: false)
    static let autoMarkEpisodesWatched = BoolPreferenceKey(UserDefaultsKeys.autoMarkEpisodesWatched.rawValue, default: false)
    static let appLockEnabled = BoolPreferenceKey(UserDefaultsKeys.appLockEnabled.rawValue, default: false)

    static let notificationsEnabled = BoolPreferenceKey(UserDefaultsKeys.notificationsEnabled.rawValue, default: true)
    static let movieNotificationsEnabled = BoolPreferenceKey(UserDefaultsKeys.notificationsMovies.rawValue, default: true)
    static let tvNotificationsEnabled = BoolPreferenceKey(UserDefaultsKeys.notificationsTV.rawValue, default: true)
    static let notificationTime = DoublePreferenceKey(UserDefaultsKeys.notificationsTime.rawValue, default: 9 * 3600)
    static let weeklyDigestEnabled = BoolPreferenceKey(UserDefaultsKeys.weeklyDigestEnabled.rawValue, default: false)
    static let weeklyDigestWeekday = IntPreferenceKey(UserDefaultsKeys.weeklyDigestWeekday.rawValue, default: 1)
    static let weeklyDigestTime = DoublePreferenceKey(UserDefaultsKeys.weeklyDigestTime.rawValue, default: 19 * 3600)

    static let discoveryAutoSync = BoolPreferenceKey(UserDefaultsKeys.discoveryAutoSync.rawValue, default: false)
    static let recommendationSource = StringPreferenceKey(UserDefaultsKeys.recommendationSource.rawValue, default: "tmdb")
    static let syncTMDBFavorites = BoolPreferenceKey(UserDefaultsKeys.syncTMDBFavorites.rawValue, default: false)
    static let tmdbAccountID = IntPreferenceKey(UserDefaultsKeys.tmdbAccountID.rawValue, default: 0)
    static let cloudSyncEnabled = BoolPreferenceKey(UserDefaultsKeys.cloudSyncEnabled.rawValue, default: false)
    static let cloudSyncURL = StringPreferenceKey(UserDefaultsKeys.cloudSyncURL.rawValue, default: "")
    static let mooreMetricsDebugMode = BoolPreferenceKey(UserDefaultsKeys.mmDebugMode.rawValue, default: false)

    static let all: [AnyPreferenceKey] = [
        themePreference.erased, themePreset.erased, backgroundIntensity.erased,
        useTitleLogos.erased, reduceVisualEffects.erased,
        hapticsEnabled.erased, audioEnabled.erased, preventSleepMode.erased,
        skipStartupTasks.erased, autoMarkEpisodesWatched.erased, appLockEnabled.erased,
        notificationsEnabled.erased, movieNotificationsEnabled.erased,
        tvNotificationsEnabled.erased, notificationTime.erased,
        weeklyDigestEnabled.erased, weeklyDigestWeekday.erased, weeklyDigestTime.erased,
        discoveryAutoSync.erased, recommendationSource.erased, syncTMDBFavorites.erased,
        tmdbAccountID.erased, cloudSyncEnabled.erased, cloudSyncURL.erased,
        mooreMetricsDebugMode.erased
    ]
}

/// Typed access over the existing raw keys. Injecting `UserDefaults` keeps tests
/// isolated without replacing `@AppStorage` at the SwiftUI boundary.
/// `UserDefaults` is thread-safe for the scalar operations used here; the
/// unchecked conformance lets this value type cross existing service boundaries.
struct PreferenceStore: @unchecked Sendable {
    static let shared = PreferenceStore()

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        registerDefaults()
    }

    func registerDefaults() {
        var values: [String: Any] = [:]
        for key in AppPreference.all {
            values[key.rawValue] = key.defaultValue.object
        }
        defaults.register(defaults: values)
    }

    func bool(_ key: BoolPreferenceKey) -> Bool {
        defaults.bool(forKey: key.rawValue)
    }

    func set(_ value: Bool, for key: BoolPreferenceKey) {
        defaults.set(value, forKey: key.rawValue)
    }

    func int(_ key: IntPreferenceKey) -> Int {
        defaults.integer(forKey: key.rawValue)
    }

    func set(_ value: Int, for key: IntPreferenceKey) {
        defaults.set(value, forKey: key.rawValue)
    }

    func double(_ key: DoublePreferenceKey) -> Double {
        defaults.double(forKey: key.rawValue)
    }

    func set(_ value: Double, for key: DoublePreferenceKey) {
        defaults.set(value, forKey: key.rawValue)
    }

    func string(_ key: StringPreferenceKey) -> String {
        defaults.string(forKey: key.rawValue) ?? key.defaultValue
    }

    func set(_ value: String, for key: StringPreferenceKey) {
        defaults.set(value, forKey: key.rawValue)
    }

    func resetPreferences() {
        for key in AppPreference.all {
            defaults.removeObject(forKey: key.rawValue)
        }
        registerDefaults()
    }
}
