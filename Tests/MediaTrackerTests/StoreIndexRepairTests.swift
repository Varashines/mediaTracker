import XCTest
import SQLite3
@testable import MediaTracker

/// Guards the index-repair pass that runs before SwiftData opens an existing
/// store. The pass must be additive: it may create indexes, never touch rows,
/// and must stay safe to run on every launch (and on stores it does not own).
final class StoreIndexRepairTests: XCTestCase {
    private var workDirectory: URL!

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreIndexRepairTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDirectory)
    }

    func testCreatesExpectedIndexesWithoutTouchingRows() throws {
        let url = workDirectory.appendingPathComponent("default.store")
        try makeStore(at: url, rows: 3)

        XCTAssertTrue(StoreIndexRepair.run(at: url))

        let present = try indexNames(at: url)
        for expected in StoreIndexRepair.indexNames {
            XCTAssertTrue(present.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(try count(of: "ZMEDIAITEM", at: url), 3)
        XCTAssertEqual(try count(of: "ZTVEPISODE", at: url), 3)
        XCTAssertEqual(try integrityCheck(at: url), "ok")
    }

    func testSecondRunIsIdempotentAndPreservesData() throws {
        let url = workDirectory.appendingPathComponent("default.store")
        try makeStore(at: url, rows: 2)

        XCTAssertTrue(StoreIndexRepair.run(at: url))
        XCTAssertTrue(StoreIndexRepair.run(at: url))

        XCTAssertEqual(try countOfRepairIndexes(at: url), StoreIndexRepair.indexNames.count)
        XCTAssertEqual(try count(of: "ZMEDIAITEM", at: url), 2)
        XCTAssertEqual(try integrityCheck(at: url), "ok")
    }

    func testSkipsTablesThatDoNotExist() throws {
        let url = workDirectory.appendingPathComponent("other.store")
        try makeStore(at: url, rows: 1, includeEpisodeTable: false)

        XCTAssertTrue(StoreIndexRepair.run(at: url))

        let present = try indexNames(at: url)
        XCTAssertTrue(present.contains("idx_mt_mediaitem_soft_added"))
        XCTAssertFalse(present.contains("idx_mt_episode_show_watched"))
        XCTAssertEqual(try integrityCheck(at: url), "ok")
    }

    func testMissingFileIsNotAnError() {
        XCTAssertTrue(StoreIndexRepair.run(at: workDirectory.appendingPathComponent("absent.store")))
    }

    /// The model cannot declare a staged unique constraint, so the store enforces
    /// `MediaCollection.id` uniqueness instead.
    func testCreatesUniqueCollectionIDIndexAndRejectsDuplicateIDs() throws {
        let url = workDirectory.appendingPathComponent("default.store")
        try makeStore(at: url, rows: 1)
        try makeCollectionTable(at: url, ids: ["A", "B"])

        XCTAssertTrue(StoreIndexRepair.run(at: url))

        XCTAssertTrue(try indexNames(at: url).contains(StoreIndexRepair.collectionIDIndexName))
        let rc = try withStore(url) { db in
            sqlite3_exec(db, "INSERT INTO ZMEDIACOLLECTION (Z_PK, ZID) VALUES (99, 'A');", nil, nil, nil)
        }
        XCTAssertNotEqual(rc, SQLITE_OK, "the unique index must reject a duplicate collection id")
        XCTAssertEqual(try integrityCheck(at: url), "ok")
    }

    /// Legacy stores may already contain duplicates. Installing the unique index
    /// must wait until the dedupe repair has merged them, then succeed on retry.
    func testUniqueCollectionIDIndexIsDeferredUntilDuplicatesAreMerged() throws {
        let url = workDirectory.appendingPathComponent("default.store")
        try makeStore(at: url, rows: 1)
        try makeCollectionTable(at: url, ids: ["duplicate", "duplicate"])

        XCTAssertTrue(StoreIndexRepair.run(at: url))
        XCTAssertFalse(
            try indexNames(at: url).contains(StoreIndexRepair.collectionIDIndexName),
            "an index over duplicate ids must not be attempted"
        )
        XCTAssertFalse(StoreIndexRepair.ensureCollectionUniqueness(at: url))

        try withStore(url) { db in
            XCTAssertEqual(sqlite3_exec(db, "DELETE FROM ZMEDIACOLLECTION WHERE Z_PK = 2;", nil, nil, nil), SQLITE_OK)
        }

        XCTAssertTrue(StoreIndexRepair.ensureCollectionUniqueness(at: url))
        XCTAssertTrue(try indexNames(at: url).contains(StoreIndexRepair.collectionIDIndexName))
        XCTAssertEqual(try integrityCheck(at: url), "ok")
    }

    func testCollectionIndexIsSkippedWhenTableIsAbsent() throws {
        let url = workDirectory.appendingPathComponent("other.store")
        try makeStore(at: url, rows: 1)

        XCTAssertTrue(StoreIndexRepair.run(at: url))

        XCTAssertFalse(try indexNames(at: url).contains(StoreIndexRepair.collectionIDIndexName))
    }

    // MARK: - Helpers

    private func makeCollectionTable(at url: URL, ids: [String]) throws {
        try withStore(url) { db in
            XCTAssertEqual(
                sqlite3_exec(db, "CREATE TABLE ZMEDIACOLLECTION (Z_PK INTEGER PRIMARY KEY, ZID TEXT);", nil, nil, nil),
                SQLITE_OK
            )
            for (index, id) in ids.enumerated() {
                XCTAssertEqual(
                    sqlite3_exec(db, "INSERT INTO ZMEDIACOLLECTION (Z_PK, ZID) VALUES (\(index + 1), '\(id)');", nil, nil, nil),
                    SQLITE_OK
                )
            }
        }
    }

    private func makeStore(at url: URL, rows: Int, includeEpisodeTable: Bool = true) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        guard let db else { return XCTFail("could not open test store") }
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE ZMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZISSOFTDELETED INTEGER, ZDATEADDED REAL, ZSTOREDISUPCOMING INTEGER);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        if includeEpisodeTable {
            XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ZTVEPISODE (Z_PK INTEGER PRIMARY KEY, ZSHOWID INTEGER, ZISWATCHED INTEGER);", nil, nil, nil), SQLITE_OK)
        }
        for i in 1...rows {
            XCTAssertEqual(sqlite3_exec(db, "INSERT INTO ZMEDIAITEM VALUES (\(i), 0, \(i), 0);", nil, nil, nil), SQLITE_OK)
            if includeEpisodeTable {
                XCTAssertEqual(sqlite3_exec(db, "INSERT INTO ZTVEPISODE VALUES (\(i), 42, \(i % 2));", nil, nil, nil), SQLITE_OK)
            }
        }
    }

    private func withStore<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        guard let db else { throw NSError(domain: "StoreIndexRepairTests", code: 1) }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private func indexNames(at url: URL) throws -> Set<String> {
        try withStore(url) { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='index';", -1, &statement, nil), SQLITE_OK)
            guard let statement else { return [] }
            defer { sqlite3_finalize(statement) }
            var names = Set<String>()
            while sqlite3_step(statement) == SQLITE_ROW {
                if let raw = sqlite3_column_text(statement, 0) {
                    names.insert(String(cString: raw))
                }
            }
            return names
        }
    }

    private func countOfRepairIndexes(at url: URL) throws -> Int {
        try withStore(url) { db in
            var statement: OpaquePointer?
            let sql = "SELECT count(*) FROM sqlite_master WHERE type='index' AND name LIKE 'idx_mt_%';"
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
            guard let statement else { return -1 }
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    private func count(of table: String, at url: URL) throws -> Int {
        try withStore(url) { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM \(table);", -1, &statement, nil), SQLITE_OK)
            guard let statement else { return -1 }
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    private func integrityCheck(at url: URL) throws -> String {
        try withStore(url) { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &statement, nil), SQLITE_OK)
            guard let statement else { return "" }
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            guard let raw = sqlite3_column_text(statement, 0) else { return "" }
            return String(cString: raw)
        }
    }
}
