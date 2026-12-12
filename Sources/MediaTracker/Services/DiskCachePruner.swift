import Foundation

/// Bounded, age-aware cleanup for disposable caches and old recovery artifacts.
/// Live database files and the newest recovery backups are never selected.
enum DiskCachePruner {
    static let defaultMaxBytes = 128 * 1024 * 1024
    static let defaultMaxAge: TimeInterval = .days30

    nonisolated static func prune(
        directory: URL,
        maxAge: TimeInterval = defaultMaxAge,
        maxBytes: Int = defaultMaxBytes,
        now: Date = Date()
    ) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int, modified: Date)] = []
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate else { continue }
            entries.append((file, size, modified))
        }

        // Expired entries are disposable regardless of total cache size.
        for entry in entries where now.timeIntervalSince(entry.modified) > maxAge {
            try? FileManager.default.removeItem(at: entry.url)
        }
        entries.removeAll { now.timeIntervalSince($0.modified) > maxAge }

        // If still over budget, evict oldest-first until under the cap.
        let remaining = entries.reduce(0) { $0 + $1.size }
        guard remaining > maxBytes else { return }
        var bytes = remaining
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            guard bytes > maxBytes else { break }
            try? FileManager.default.removeItem(at: entry.url)
            bytes -= entry.size
        }
    }

    /// The decoded-image directory used by older builds. Current image loading
    /// uses NSCache + URLCache and no longer reads or writes this directory.
    nonisolated static func removeLegacyDecodedImages(in storeDirectory: URL) {
        try? FileManager.default.removeItem(at: storeDirectory.appendingPathComponent("CachedImages"))
    }

    nonisolated static func pruneRecoveryBackups(in storeDirectory: URL, keep: Int = 3) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: storeDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let backups = files.filter {
            $0.lastPathComponent.hasPrefix("default_corrupted_v") && $0.lastPathComponent.hasSuffix(".store")
        }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }

        for backup in backups.dropFirst(keep) {
            let base = backup.deletingPathExtension()
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-shm"))
            try? FileManager.default.removeItem(at: base.appendingPathExtension("version"))
            try? FileManager.default.removeItem(at: base.appendingPathExtension("recovery.log"))
        }
    }

    nonisolated static func pruneAutomatedBackups(
        in directory: URL = (try? StoreLocation.autoBackupDirectory()) ?? URL.applicationSupportDirectory.appendingPathComponent("AutoBackups"),
        keep: Int = 5
    ) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let backups = files.compactMap { url -> (URL, Date)? in
            guard ["json", "mtbackup"].contains(url.pathExtension),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate else { return nil }
            return (url, modified)
        }.sorted { $0.1 > $1.1 }

        for backup in backups.dropFirst(keep) {
            try? FileManager.default.removeItem(at: backup.0)
        }
    }

    /// Pre-migration safety copies under `Backups/` have no natural expiry and
    /// previously grew without bound. Keep only the newest few.
    nonisolated static func prunePreChangeBackups(
        in storeDirectory: URL,
        keep: Int = 3
    ) {
        let directory = storeDirectory.appendingPathComponent("Backups", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let backups = files.filter {
            $0.lastPathComponent.hasPrefix("default.store.pre-") &&
            !$0.lastPathComponent.hasSuffix("-wal") &&
            !$0.lastPathComponent.hasSuffix("-shm")
        }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }

        for backup in backups.dropFirst(keep) {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-shm"))
        }
    }

    /// Older installers left full store copies beside the live database. Keep
    /// only the two newest legacy copies and their SQLite sidecars.
    nonisolated static func pruneLegacyRootBackups(in storeDirectory: URL, keep: Int = 2) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: storeDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let backups = files.filter {
            $0.lastPathComponent.hasPrefix("default.store.bak") &&
            !$0.lastPathComponent.hasSuffix("-wal") &&
            !$0.lastPathComponent.hasSuffix("-shm")
        }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left > right
        }

        for backup in backups.dropFirst(keep) {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: backup.path + "-shm"))
        }
    }
}
