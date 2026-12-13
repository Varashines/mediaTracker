import Foundation
import SQLite3

/// Creates query-shaped indexes that SwiftData cannot retrofit onto an existing
/// store. Lightweight migration adds columns; it does not add indexes, so the
/// declared `#Index` on `TVEpisode` never reached stores created before it.
///
/// This only creates indexes — no rows are read, modified or deleted. Everything
/// runs in one transaction and is idempotent (`IF NOT EXISTS`).
enum StoreIndexRepair {
    private struct IndexSpec {
        let name: String
        let table: String
        let columns: [String]
        let sql: String

        init(_ name: String, _ table: String, _ columns: [String], _ sql: String) {
            self.name = name
            self.table = table
            self.columns = columns
            self.sql = sql
        }
    }

    /// Kept deliberately narrow. These were measured against a copy of a real
    /// library (869 titles, 14,595 episodes, 460 shows):
    ///
    /// - `ZTVEPISODE(ZSHOWID, ZISWATCHED)` — the declared `#Index` never reached
    ///   existing stores, so every per-show fetch scanned all 14,595 episodes.
    ///   1.11 ms → 0.47 ms per show, and a full 460-show refresh visits ~6.3M
    ///   fewer rows. This is the one that matters.
    /// - `ZMEDIAITEM(ZISSOFTDELETED, ZDATEADDED)` — ordered recents stop building
    ///   a temp B-tree; the win grows with library size.
    /// - `ZMEDIAITEM(ZISSOFTDELETED, ZSTOREDISUPCOMING)` — small but consistent
    ///   win for the Upcoming surface.
    ///
    /// Indexes on `ZTYPEVALUE`/`ZTASTEVALUE`/`ZSTOREDSMARTBADGELABEL` were
    /// dropped: `typeValue = 'Movie'` matches 409 of 869 rows, so the index scan
    /// was no faster than a table scan, and each extra index taxes every write.
    /// `stateValue` is already the leading column of the declared SwiftData index.
    private static let indexes: [IndexSpec] = [
        .init("idx_mt_mediaitem_soft_added", "ZMEDIAITEM",
              ["ZISSOFTDELETED", "ZDATEADDED"],
              "CREATE INDEX IF NOT EXISTS idx_mt_mediaitem_soft_added ON ZMEDIAITEM(ZISSOFTDELETED, ZDATEADDED);"),
        .init("idx_mt_mediaitem_soft_upcoming", "ZMEDIAITEM",
              ["ZISSOFTDELETED", "ZSTOREDISUPCOMING"],
              "CREATE INDEX IF NOT EXISTS idx_mt_mediaitem_soft_upcoming ON ZMEDIAITEM(ZISSOFTDELETED, ZSTOREDISUPCOMING);"),
        .init("idx_mt_episode_show_watched", "ZTVEPISODE",
              ["ZSHOWID", "ZISWATCHED"],
              "CREATE INDEX IF NOT EXISTS idx_mt_episode_show_watched ON ZTVEPISODE(ZSHOWID, ZISWATCHED);"),
    ]

    static let indexNames = indexes.map(\.name)

    /// Returns true when the index pass committed (or the store does not exist).
    @discardableResult
    static func run(at storeURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return true }

        var db: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            AppLogger.error("Index repair could not open the store", logger: AppLogger.data)
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            AppLogger.error("Index repair could not start a transaction", logger: AppLogger.data)
            return false
        }

        var created = 0
        for spec in indexes {
            guard table(db, spec.table, hasColumns: spec.columns) else { continue }
            guard sqlite3_exec(db, spec.sql, nil, nil, nil) == SQLITE_OK else {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                AppLogger.error("Index repair failed on \(spec.name)", logger: AppLogger.data)
                return false
            }
            created += 1
        }

        guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            AppLogger.error("Index repair could not commit", logger: AppLogger.data)
            return false
        }

        if created > 0 {
            AppLogger.info("Ensured \(created) query indexes on the store", logger: AppLogger.data)
        }
        return true
    }

    private static func table(_ db: OpaquePointer, _ name: String, hasColumns columns: [String]) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(name));", -1, &statement, nil) == SQLITE_OK,
              let statement else { return false }
        defer { sqlite3_finalize(statement) }

        var found = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 1) {
                found.insert(String(cString: raw))
            }
        }
        return !found.isEmpty && columns.allSatisfy(found.contains)
    }
}
