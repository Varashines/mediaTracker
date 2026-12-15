import Foundation
import SwiftData
import SQLite3
import os

/// Owns the app's SwiftData store location.
///
/// The production store MUST live in the app's own directory
/// (`~/Library/Application Support/MediaTracker/default.store`), never the
/// shared SwiftData default path (`~/Library/Application Support/default.store`).
/// System daemons (observed: `/usr/libexec/icloudmailagent` on macOS 26 beta,
/// Sep 2026) create their own SwiftData stores at that shared default path and
/// clobber whatever is there — which silently replaced the entire library once.
/// The one-time migration moves an owned legacy store into the app's directory;
/// a foreign store at the legacy path is detected and left untouched.
enum StoreLocation {
    static let devBundleIdentifier = "com.vara.mediatracker.dev"
    static let devDirectoryName = "MediaTracker Dev"
    static let productionDirectoryName = "MediaTracker"
    static let storeFilename = "default.store"

    static var isDevBundle: Bool {
        Bundle.main.bundleIdentifier == devBundleIdentifier
    }

    // MARK: - Automated backups

    /// App-scoped automated backups. They used to live in the shared
    /// `Application Support/AutoBackups`, which is not app-specific and can be
    /// clobbered by another app.
    static func autoBackupDirectory() throws -> URL {
        let directory = try dataDirectory().appendingPathComponent("AutoBackups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Moves backups written by older builds out of the shared folder. Runs once
    /// at launch; unrelated files in the legacy folder are left untouched.
    static func migrateLegacyAutoBackupsIfNeeded() {
        let fm = FileManager.default
        let legacy = URL.applicationSupportDirectory.appendingPathComponent("AutoBackups", isDirectory: true)
        guard let files = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil) else { return }
        let owned = files.filter { $0.lastPathComponent.hasPrefix("MediaTracker_Auto_") }
        guard !owned.isEmpty, let destination = try? autoBackupDirectory() else { return }

        for file in owned {
            let target = destination.appendingPathComponent(file.lastPathComponent)
            guard !fm.fileExists(atPath: target.path) else { continue }
            try? fm.moveItem(at: file, to: target)
        }
        AppLogger.info("Moved \(owned.count) automated backup(s) into the app directory", logger: AppLogger.data)

        if let remaining = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil), remaining.isEmpty {
            try? fm.removeItem(at: legacy)
        }
    }

    // MARK: - Corruption-recovery backups

    /// Suffix appended to the store path for SQLite's write-ahead log and shared
    /// memory file. CoreData/SwiftData name these `default.store-wal` and
    /// `default.store-shm` — *not* `default.store.wal`, which is what
    /// `appendingPathExtension("wal")` produces. Every sidecar copy that used the
    /// extension form silently pointed at a file that never existed.
    static let storeSidecarSuffixes = ["-wal", "-shm"]

    /// The `-wal`/`-shm` files that belong to `storeURL`.
    static func sidecarURLs(for storeURL: URL) -> [URL] {
        storeSidecarSuffixes.map { URL(fileURLWithPath: storeURL.path + $0) }
    }

    /// Whether a backup recorded by `recordedVersion` may be offered to a release
    /// running `currentVersion`.
    ///
    /// A backup is eligible when it was written by this version or an older one.
    /// The previous rule required the *same* major, so bumping the major version —
    /// exactly when a breaking schema change ships — made every prior backup
    /// ineligible and disabled the recovery path. A backup from a newer app is still
    /// refused: this build cannot know its schema. Accepts the dotted form read from
    /// `CFBundleShortVersionString` ("10.1.0") and the underscore form ("10_1_0")
    /// that older builds derived from the backup's file name.
    static func isCompatibleBackupVersion(_ recordedVersion: String, currentVersion: String) -> Bool {
        guard let recorded = versionComponents(of: recordedVersion),
              let current = versionComponents(of: currentVersion)
        else { return false }
        return recorded <= current
    }

    /// Parses "10.1.2", "10_1_2" or "10" into comparable components. Missing
    /// components count as zero; anything non-numeric fails.
    static func versionComponents(of version: String) -> (major: Int, minor: Int, patch: Int)? {
        let normalized = version
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: ".")
        let parts = normalized.split(separator: ".")
        guard let major = parts.first.flatMap({ Int($0) }) else { return nil }
        let minor = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let patch = parts.count > 2 ? Int(parts[2]) ?? 0 : 0
        return (major, minor, patch)
    }

    static func majorVersionComponent(of version: String) -> String? {
        let normalized = version
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: ".")
        guard let major = normalized.split(separator: ".").first, !major.isEmpty else { return nil }
        return String(major)
    }

    /// Restores `backupURL` over `storeURL`, preserving whatever is currently there.
    ///
    /// Returns `true` only when the store file was actually replaced, so the caller can
    /// decide whether the one-shot restore flag has been earned. A store that cannot be
    /// preserved first is left alone rather than overwritten: a failed restore must not
    /// become a second data loss.
    ///
    /// The backup is validated and staged beside the live store before anything live is
    /// removed. The current store is preserved *with* its `-wal`/`-shm` sidecars, so
    /// transactions that only exist in the WAL are not lost if the restore fails.
    @discardableResult
    static func restoreBackup(at backupURL: URL, over storeURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupURL.path),
              legacyStoreContainsMediaTrackerSchema(backupURL) else {
            AppLogger.data.error("♻️ Refusing to restore: backup is missing or not a readable MediaTracker store")
            return false
        }

        let storeDirectory = storeURL.deletingLastPathComponent()
        let preservedURL = storeDirectory.appendingPathComponent("default_current_saved.store")
        let stagedURL = storeDirectory.appendingPathComponent("default.restore_staged_\(UUID().uuidString).store")

        removeStoreFamily(at: preservedURL)
        if fm.fileExists(atPath: storeURL.path) {
            do {
                try copyStoreFamily(from: storeURL, to: preservedURL)
            } catch {
                AppLogger.data.error("♻️ Refusing to restore: could not preserve the current store (\(error.localizedDescription, privacy: .public))")
                removeStoreFamily(at: preservedURL)
                return false
            }
        }

        // Copy the backup (and optional sidecars) into a staging family first. Any
        // copy failure leaves the live store untouched.
        do {
            try copyStoreFamily(from: backupURL, to: stagedURL)
        } catch {
            AppLogger.data.error("♻️ Backup restore failed while staging: \(error.localizedDescription, privacy: .public)")
            removeStoreFamily(at: stagedURL)
            return false
        }

        // Remove the live store *and* its sidecars. A stale -wal left beside a
        // restored store would replay transactions that belong to the old one.
        removeStoreFamily(at: storeURL)

        do {
            try fm.moveItem(at: stagedURL, to: storeURL)
            for (source, destination) in zip(sidecarURLs(for: stagedURL), sidecarURLs(for: storeURL))
            where fm.fileExists(atPath: source.path) {
                try fm.moveItem(at: source, to: destination)
            }
        } catch {
            AppLogger.data.error("♻️ Backup restore failed while swapping: \(error.localizedDescription, privacy: .public)")
            removeStoreFamily(at: storeURL)
            removeStoreFamily(at: stagedURL)
            // Put the original family back so a failed restore never leaves the app
            // with no store at all.
            if fm.fileExists(atPath: preservedURL.path) {
                do {
                    try copyStoreFamily(from: preservedURL, to: storeURL)
                } catch {
                    AppLogger.data.error("♻️ Could not reinstate the live store after a failed restore: \(error.localizedDescription, privacy: .public)")
                }
            }
            return false
        }

        return fm.fileExists(atPath: storeURL.path)
    }

    /// Removes a store file together with its CoreData-named sidecars.
    static func removeStoreFamily(at url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        for sidecar in sidecarURLs(for: url) { try? fm.removeItem(at: sidecar) }
    }

    /// Copies a store file and any sidecars that exist beside it.
    private static func copyStoreFamily(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        removeStoreFamily(at: destination)
        try fm.copyItem(at: source, to: destination)
        for (src, dst) in zip(sidecarURLs(for: source), sidecarURLs(for: destination))
        where fm.fileExists(atPath: src.path) {
            try fm.copyItem(at: src, to: dst)
        }
    }

    /// The app's own Application Support directory — `MediaTracker` in production,
    /// `MediaTracker Dev` for the isolated dev bundle. Created if missing.
    static func dataDirectory() throws -> URL {
        let applicationSupportDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = applicationSupportDirectory.appendingPathComponent(
            isDevBundle ? devDirectoryName : productionDirectoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func makeConfiguration(schema: Schema) throws -> ModelConfiguration {
        let applicationSupportDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )

        let storeDirectory = try dataDirectory()
        let storeURL = storeDirectory.appendingPathComponent(storeFilename)

        if isDevBundle {
            return ModelConfiguration(schema: schema, url: storeURL)
        }

        migrateLegacyStoreIfNeeded(newStoreURL: storeURL, applicationSupportDirectory: applicationSupportDirectory)
        return ModelConfiguration(schema: schema, url: storeURL)
    }

    /// One-time migration of the legacy shared-path store into the app's own
    /// directory. Only runs when the new store doesn't exist yet, and only when
    /// the legacy file actually contains MediaTracker tables — a foreign store
    /// at the legacy path (e.g. a system daemon's) is left completely alone.
    static func migrateLegacyStoreIfNeeded(newStoreURL: URL, applicationSupportDirectory: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: newStoreURL.path) else { return }

        let legacyURL = applicationSupportDirectory.appendingPathComponent(storeFilename)
        guard fm.fileExists(atPath: legacyURL.path) else { return }
        guard legacyStoreContainsMediaTrackerSchema(legacyURL) else {
            AppLogger.data.warning("🚚 Legacy default.store holds foreign tables — not migrating (another app owns it)")
            return
        }

        do {
            for suffix in ["", "-wal", "-shm"] {
                let source = URL(fileURLWithPath: legacyURL.path + suffix)
                guard fm.fileExists(atPath: source.path) else { continue }
                let destination = URL(fileURLWithPath: newStoreURL.path + suffix)
                try fm.moveItem(at: source, to: destination)
            }
            AppLogger.data.warning("🚚 Migrated legacy store to app-owned directory: \(newStoreURL.path, privacy: .public)")
        } catch {
            // If the move partially failed, abort cleanly: creating the
            // container at the new URL would then start from a fresh store.
            AppLogger.data.error("🚚 Legacy store migration failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Checks the legacy SQLite file actually contains MediaTracker's schema
    /// (`ZMEDIAITEM`) before claiming it. Opened read-write because read-only
    /// opens of WAL-mode databases need to create a -shm beside the file.
    static func legacyStoreContainsMediaTrackerSchema(_ url: URL) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, db != nil else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        // The file may still be held by the store that just wrote it — this runs at
        // launch, and in tests immediately after a container is created. Without a busy
        // timeout a transient lock reads as "not our schema", and the legacy store is
        // abandoned instead of migrated.
        sqlite3_busy_timeout(db, 2000)

        var statement: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'ZMEDIAITEM' LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, statement != nil else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
    }
}
