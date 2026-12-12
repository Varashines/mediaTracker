import Foundation
import SwiftData

actor BackgroundOperationGate {
    static let shared = BackgroundOperationGate()

    private var isRunning: [String: Bool] = [:]
    private let storeResource = "swiftdata_store"

    func perform(label: String, container: ModelContainer, operation: @Sendable () async throws -> Void) async throws {
        guard !(isRunning[storeResource] ?? false) else {
            AppLogger.debug("⏭️ Skipping \(label) — already running", logger: AppLogger.background)
            return
        }
        isRunning[storeResource] = true
        defer { isRunning[storeResource] = false }
        try await operation()
    }

    func performHeal(label: String = "heal", container: ModelContainer, operation: @Sendable () async throws -> Void) async throws {
        try await perform(label: label, container: container, operation: operation)
    }

    func performHealIfIdle(label: String = "heal", container: ModelContainer, operation: @Sendable () async throws -> Void) async throws -> Bool {
        guard !(isRunning[storeResource] ?? false) else { return false }
        isRunning[storeResource] = true
        defer { isRunning[storeResource] = false }
        try await operation()
        return true
    }

    func performSync(label: String = "sync", container: ModelContainer, operation: @Sendable () async throws -> Void) async throws {
        try await perform(label: label, container: container, operation: operation)
    }

    func performExtract(label: String = "extract", container: ModelContainer, operation: @Sendable () async throws -> Void) async throws {
        try await perform(label: label, container: container, operation: operation)
    }

    /// Runs heal then sync while holding the gate for the whole sequence. Releasing
    /// the gate between them let another operation interleave with the sync.
    func performBoth(label: String = "maintenance", container: ModelContainer, heal: @Sendable () async throws -> Void, sync: @Sendable () async throws -> Void) async throws {
        try await perform(label: label, container: container) {
            try await heal()
            try await sync()
        }
    }
}
