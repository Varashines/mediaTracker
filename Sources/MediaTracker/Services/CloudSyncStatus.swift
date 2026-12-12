import Foundation

/// App-wide, non-blocking cloud sync health. Credentials and sync payloads stay
/// in CloudSyncService; this only carries presentation state.
@Observable @MainActor
final class CloudSyncStatus {
    static let shared = CloudSyncStatus()

    var isSyncing = false
    var lastError: String?
    var retryRequested = false
    var lastSuccess: Date? = {
        let timestamp = UserDefaults.standard.double(forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }()

    private init() {}

    func begin() {
        isSyncing = true
        lastError = nil
        retryRequested = false
    }

    func succeed() {
        isSyncing = false
        lastError = nil
        lastSuccess = Date()
    }

    func fail(_ message: String) {
        isSyncing = false
        lastError = message
    }

    func dismissError() {
        lastError = nil
        retryRequested = false
    }
}
