import Foundation
import SwiftUI

/// Developer-only switches for opt-in optimizations and diagnostics. Ordinary
/// settings, migrations, credentials, and unconditional correctness fixes do not
/// belong here.
enum AppFeature: String, CaseIterable, Sendable {
    case libraryQueryDiagnostics

    var owner: String {
        switch self {
        case .libraryQueryDiagnostics: return "Library query/performance"
        }
    }

    var removalCondition: String {
        switch self {
        case .libraryQueryDiagnostics:
            return "Remove once query timing is covered by the benchmark runbook and Instruments."
        }
    }

    func defaultEnabled(in context: BuildContext) -> Bool {
        switch context {
        case .debug:
            return self == .libraryQueryDiagnostics
        case .release, .tests:
            return false
        }
    }
}

enum BuildContext: String, Sendable {
    case debug
    case release
    case tests
}

struct AppConfiguration: Sendable {    let buildContext: BuildContext
    let featureOverrides: [AppFeature: Bool]

    init(
        buildContext: BuildContext,
        featureOverrides: [AppFeature: Bool] = [:]
    ) {
        self.buildContext = buildContext
        self.featureOverrides = featureOverrides
    }

    func isEnabled(_ feature: AppFeature) -> Bool {
        if let override = featureOverrides[feature] { return override }
        return feature.defaultEnabled(in: buildContext)
    }

    static var current: AppConfiguration {
        #if DEBUG
        let overrideKey = "feature.\(AppFeature.libraryQueryDiagnostics.rawValue)"
        if let override = UserDefaults.standard.object(forKey: overrideKey) as? Bool {
            return AppConfiguration(
                buildContext: .debug,
                featureOverrides: [.libraryQueryDiagnostics: override]
            )
        }
        return AppConfiguration(buildContext: .debug)
        #else
        return AppConfiguration(buildContext: .release)
        #endif
    }
}

private struct AppConfigurationEnvironmentKey: EnvironmentKey {
    static let defaultValue = AppConfiguration.current
}

extension EnvironmentValues {
    var appConfiguration: AppConfiguration {
        get { self[AppConfigurationEnvironmentKey.self] }
        set { self[AppConfigurationEnvironmentKey.self] = newValue }
    }
}
