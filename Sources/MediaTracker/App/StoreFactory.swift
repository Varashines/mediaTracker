import Foundation
import SwiftData

/// Store construction and fail-safe recovery, separated from app composition.
struct StoreStartupError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
enum StoreFactory {
    static func makeModelContainer() throws -> ModelContainer {
        // Declared once in SchemaV1 so the version chain and the live schema cannot drift.
        let schema = Schema.current

        let modelConfiguration: ModelConfiguration
        do {
            modelConfiguration = try StoreLocation.makeConfiguration(schema: schema)
        } catch {
            throw StoreStartupError(message: "Failed to configure the MediaTracker store: \(error.localizedDescription)")
        }
        let isDevelopmentStore = StoreLocation.isDevBundle

        // Check for backup files from a previous corruption recovery.
        // On the first launch after adding a backup, try the newest compatible backup first.
        // `restoreBackup` validates the backup and preserves the current store family before
        // touching anything live, so a bad candidate is skipped for the next older one.
        // If every candidate fails, the catch block below backs up the store again and creates
        // a fresh one.
        let storeURL = modelConfiguration.url
        let storeDir = storeURL.deletingLastPathComponent()
        defer {
            Task.detached(priority: .utility) {
                await FileIOActor.shared.run {
                    DiskCachePruner.removeLegacyDecodedImages(in: storeDir)
                    DiskCachePruner.pruneRecoveryBackups(in: storeDir)
                    DiskCachePruner.pruneLegacyRootBackups(in: storeDir)
                    DiskCachePruner.prunePreChangeBackups(in: storeDir)
                    DiskCachePruner.pruneAutomatedBackups()
                }
            }
        }
        let didRestoreKey = "com.vara.mediatracker.didRestoreBackup"
        if !UserDefaults.standard.bool(forKey: didRestoreKey),
           let backupFiles = try? FileManager.default.contentsOfDirectory(at: storeDir, includingPropertiesForKeys: nil) {
            // Filter: match "default_corrupted_vMAJOR_MINOR_<timestamp>.store"
            let candidates = backupFiles.filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("default_corrupted_v") && name.hasSuffix(".store")
                    && name.dropFirst(20).contains("_")
            }.sorted { lhs, rhs in
                func timestamp(_ url: URL) -> Int {
                    let stem = url.deletingPathExtension().lastPathComponent
                    return Int(stem.split(separator: "_").last ?? "") ?? 0
                }
                return timestamp(lhs) > timestamp(rhs)
            }
            // Check version compatibility: read the .version file written alongside the backup
            let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
            for backupURL in candidates {
                let versionURL = backupURL.deletingPathExtension().appendingPathExtension("version")
                guard let recordedVersion = try? String(contentsOf: versionURL, encoding: .utf8),
                      StoreLocation.isCompatibleBackupVersion(recordedVersion, currentVersion: currentVersion) else {
                    continue
                }
                AppLogger.info("Found compatible backup: \(backupURL.lastPathComponent). Restoring...")
                // Latch only once a restore actually happened. The flag used to be set
                // unconditionally — including on the launch that *creates* the first
                // backup, when none exists yet — which permanently disabled the retry.
                if StoreLocation.restoreBackup(at: backupURL, over: storeURL) {
                    UserDefaults.standard.set(true, forKey: didRestoreKey)
                    AppLogger.info("✅ Restored library from \(backupURL.lastPathComponent)")
                    break
                }
                AppLogger.error("❌ Backup found but could not be restored: \(backupURL.lastPathComponent)")
            }
        }

        // Lightweight migration adds columns, not indexes. Repair the query-shaped
        // indexes SwiftData cannot retrofit before the first query runs.
        _ = StoreIndexRepair.run(at: storeURL)

        do {
            return try ModelContainer(
                for: schema,
                migrationPlan: MediaTrackerMigrationPlan.self,
                configurations: [modelConfiguration]
            )
        } catch {
            let firstError = error
            if isDevelopmentStore {
                throw StoreStartupError(
                    message: "MediaTracker Dev could not open or migrate its store. " +
                        "The Dev store was preserved for inspection. Error: \(firstError.localizedDescription)"
                )
            }
            AppLogger.error("CRITICAL: SwiftData migration failed — backing up store before recovery: \(firstError)")

            let storeURL = modelConfiguration.url
            let rawVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
            // The file name uses underscores so the discovery filter can recognise it; the
            // sidecar records the plain dotted version so the compatibility check compares
            // like with like ("10.1.0" against "10.1.0").
            let appVersion = rawVersion.replacingOccurrences(of: ".", with: "_")
            let timestamp = Int(Date().timeIntervalSince1970)
            let backupName = "default_corrupted_v\(appVersion)_\(timestamp).store"
            let backupURL = storeURL.deletingLastPathComponent().appendingPathComponent(backupName)
            let logURL = backupURL.deletingPathExtension().appendingPathExtension("recovery.log")
            let versionURL = backupURL.deletingPathExtension().appendingPathExtension("version")

            // 1. Backup the corrupted store before deletion. Surface failures to a recovery log
            //    so we never silently destroy user data on a permission/disk error.
            var backupSucceeded = true
            do {
                try "Migration error: \(firstError)".write(to: logURL, atomically: true, encoding: .utf8)
                try rawVersion.write(to: versionURL, atomically: true, encoding: .utf8)
                try FileManager.default.copyItem(at: storeURL, to: backupURL)
            } catch {
                backupSucceeded = false
                try? "store copy failed: \(error)".write(to: logURL, atomically: true, encoding: .utf8)
                AppLogger.error("📦 Failed to back up corrupted store: \(error)")
            }
            if backupSucceeded {
                for (source, destination) in zip(
                    StoreLocation.sidecarURLs(for: storeURL),
                    StoreLocation.sidecarURLs(for: backupURL)
                ) where FileManager.default.fileExists(atPath: source.path) {
                    try? FileManager.default.copyItem(at: source, to: destination)
                }
                AppLogger.error("📦 Corrupted store backed up to: \(backupURL.path)")
            }

            // 2. Only delete if backup succeeded; otherwise bail to fatalError with context.
            if backupSucceeded {
                try? FileManager.default.removeItem(at: storeURL)
                for sidecar in StoreLocation.sidecarURLs(for: storeURL) {
                    try? FileManager.default.removeItem(at: sidecar)
                }
            } else {
                try? "store recovery aborted: backup failed; refusing to delete original store".write(
                    to: logURL, atomically: true, encoding: .utf8
                )
                throw StoreStartupError(
                    message: "The library store is damaged and could not be backed up, so it was left untouched. Recovery log: \(logURL.path). Error: \(error.localizedDescription)"
                )
            }

            // Try to restore from backup with the new migration plan.
            // If the failure was just a schema mismatch (now fixed), this will work.
            var restoredFromBackup = false
            if backupSucceeded {
                do {
                    let backupConfig = ModelConfiguration(url: backupURL)
                    AppLogger.info("Attempting to validate backup store...")
                    let _ = try ModelContainer(
                        for: schema,
                        migrationPlan: MediaTrackerMigrationPlan.self,
                        configurations: [backupConfig]
                    )
                    AppLogger.info("Backup validated. Restoring from backup...")
                    try FileManager.default.copyItem(at: backupURL, to: storeURL)
                    for (source, destination) in zip(
                        StoreLocation.sidecarURLs(for: backupURL),
                        StoreLocation.sidecarURLs(for: storeURL)
                    ) where FileManager.default.fileExists(atPath: source.path) {
                        try? FileManager.default.copyItem(at: source, to: destination)
                    }
                    let container = try ModelContainer(
                        for: schema,
                        migrationPlan: MediaTrackerMigrationPlan.self,
                        configurations: [modelConfiguration]
                    )
                    AppLogger.info("Database restored from backup.")
                    restoredFromBackup = true
                    return container
                } catch {
                    AppLogger.error("Backup restoration failed, starting fresh: \(error)")
                }
            }

            do {
                AppLogger.info("Creating fresh ModelContainer...")
                let container = try ModelContainer(
                    for: schema,
                    migrationPlan: MediaTrackerMigrationPlan.self,
                    configurations: [modelConfiguration]
                )
                if !restoredFromBackup {
                    Task { @MainActor in
                        AppErrorState.shared.storeRecoveredFromMigrationFailure = true
                    }
                }
                return container
            } catch {
                throw StoreStartupError(
                    message: "Failed to initialize the library database even after store recovery. Error: \(error.localizedDescription)"
                )
            }
        }
    }
}

extension StoreFactory {
    /// In-memory placeholder container so the app can show a recovery screen instead of crashing.
    static func makeRecoveryContainer() -> ModelContainer {
        do {
            return try ModelContainer(
                for: Schema.current,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
        } catch {
            fatalError("CRITICAL: Could not create in-memory recovery container: \(error)")
        }
    }
}
