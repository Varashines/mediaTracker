import XCTest
import SwiftData
@testable import MediaTracker

final class CollectionDedupeTests: XCTestCase {

    /// Duplicate collection UUIDs can be created by a cloud race. The repair keeps the
    /// oldest row and unions membership, seen-state, pinning and notes into it.
    @MainActor
    func testDuplicateCollectionIDsAreMergedIntoTheOldestRow() throws {
        let container = try ModelContainer(
            for: Schema([MediaItem.self, MediaCollection.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let sharedID = UUID()

        let itemA = MediaItem(id: "movie_1", title: "A", overview: "", type: .movie)
        let itemB = MediaItem(id: "movie_2", title: "B", overview: "", type: .movie)
        context.insert(itemA)
        context.insert(itemB)

        let older = MediaCollection(id: sharedID, name: "Shared", systemImage: "folder")
        older.updatedAt = Date(timeIntervalSince1970: 100)
        older.items = [itemA]
        older.completedItemIDs = ["movie_1"]
        context.insert(older)

        let newer = MediaCollection(id: sharedID, name: "Shared", systemImage: "folder")
        newer.updatedAt = Date(timeIntervalSince1970: 200)
        newer.items = [itemB]
        newer.completedItemIDs = ["movie_2"]
        newer.isPinned = true
        newer.notes = "kept"
        context.insert(newer)

        try context.save()

        let merged = try DatabaseMigrations.deduplicateCollections(in: context)
        XCTAssertEqual(merged, 1)

        let collections = try context.fetch(FetchDescriptor<MediaCollection>())
        XCTAssertEqual(collections.count, 1)
        let keeper = try XCTUnwrap(collections.first)
        XCTAssertEqual(keeper.dedupeNameSet, ["movie_1", "movie_2"])
        XCTAssertEqual(Set(keeper.completedItemIDs), ["movie_1", "movie_2"])
        XCTAssertTrue(keeper.isPinned, "pinning survives the merge")
        XCTAssertEqual(keeper.notes, "kept", "notes are preserved when the keeper has none")
        XCTAssertEqual(keeper.updatedAt, Date(timeIntervalSince1970: 200))
    }

    /// Opening a store written by a V1-only build with the V2 plan must keep its rows.
    @MainActor
    func testOpeningAnExistingV1StoreWithTheV2PlanKeepsData() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("schema-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("default.store")

        do {
            let legacy = try ModelContainer(
                for: Schema(SchemaV1.models),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            let context = ModelContext(legacy)
            context.insert(MediaItem(id: "movie_1", title: "Kept", overview: "", type: .movie))
            try context.save()
        }

        let upgraded = try ModelContainer(
            for: Schema(versionedSchema: SchemaV2.self),
            migrationPlan: MediaTrackerMigrationPlan.self,
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = ModelContext(upgraded)
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["movie_1"])
    }
}

private extension MediaCollection {
    var dedupeNameSet: Set<String> { Set(items.map(\.id)) }
}
