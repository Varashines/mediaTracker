import XCTest
import SwiftData
import SQLite3
@testable import MediaTracker

/// The legacy watch-date migration is gated by a one-shot flag. An unreadable
/// legacy store must leave that flag unset so the next launch retries instead of
/// treating a failed read as "nothing to import".
@MainActor
final class WatchDatesMigrationTests: XCTestCase {
    private var workDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        await MainActor.run {
            workDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WatchDatesMigrationTests-\(UUID().uuidString)", isDirectory: true)
            try! FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            if let workDirectory {
                try? FileManager.default.removeItem(at: workDirectory)
            }
        }
        try await super.tearDown()
    }

    func testUnreadableLegacyStoreLeavesRetryFlagUnset() async throws {
        let flag = "watchDatesMigrationV1"
        UserDefaults.standard.removeObject(forKey: flag)
        defer { UserDefaults.standard.removeObject(forKey: flag) }

        let corrupt = workDirectory.appendingPathComponent("default.store")
        try Data("this is not a sqlite database".utf8).write(to: corrupt)

        let container = try makeContainer()
        await DatabaseMigrations.migrateWatchDatesFromLegacyStoreIfNeeded(
            container: container,
            legacyStoreURL: corrupt
        )

        XCTAssertFalse(
            UserDefaults.standard.bool(forKey: flag),
            "a failed read must not permanently mark the migration as done"
        )
    }

    func testReadDatesReturnsNilForNonDatabaseFile() throws {
        let corrupt = workDirectory.appendingPathComponent("default.store")
        try Data("not sqlite".utf8).write(to: corrupt)

        let dates = DatabaseMigrations.readDates(
            path: corrupt.path,
            query: "SELECT ZID, ZLASTINTERACTIONDATE FROM ZMEDIAITEM WHERE ZLASTINTERACTIONDATE IS NOT NULL"
        )

        XCTAssertNil(dates, "an unreadable file must be distinguishable from an empty table")
    }

    func testReadDatesReadsStoredValues() throws {
        let url = workDirectory.appendingPathComponent("legacy.store")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(
            sqlite3_exec(
                handle,
                """
                CREATE TABLE ZMEDIAITEM (ZID TEXT, ZLASTINTERACTIONDATE REAL);
                INSERT INTO ZMEDIAITEM VALUES ('movie_1', 12345.0);
                """,
                nil, nil, nil
            ),
            SQLITE_OK
        )

        let dates = DatabaseMigrations.readDates(
            path: url.path,
            query: "SELECT ZID, ZLASTINTERACTIONDATE FROM ZMEDIAITEM WHERE ZLASTINTERACTIONDATE IS NOT NULL"
        )

        XCTAssertEqual(dates?["movie_1"]?.timeIntervalSinceReferenceDate ?? 0, 12345.0, accuracy: 0.001)
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self,
            MediaCollection.self, WatchCycle.self, WatchEvent.self
        ])
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }
}
