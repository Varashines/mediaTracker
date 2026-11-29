import XCTest
import SwiftData
@testable import MediaTracker

@MainActor
final class Phase4ArchitectureTests: MTTestCase {
    private func makeContainer() -> ModelContainer {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self,
            CastMember.self, MediaCollection.self, NetworkEntity.self, GenreEntity.self, LanguageEntity.self
        ])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try! ModelContainer(for: schema, configurations: [config])
    }

    func testPurgeSleepCachePreservesDisplaySnapshot() throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "sleep", title: "Sleep Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let viewModel = MediaViewModel()
        let metadata = MediaThumbnailMetadata(item: item)
        viewModel.display.displayedItems = [metadata]
        viewModel.display.recentlyAddedItems = [metadata]
        viewModel.display.homeContinueWatchingItems = [metadata]
        viewModel.display.featuredUpcomingItems = [metadata]
        viewModel.display.groupedItems = [("Group", [metadata])]
        viewModel.display.pickOfTheDay = [metadata]
        viewModel.display.recommendations = [metadata]
        viewModel.display.recommendationsFetched = true

        viewModel.purgeSleepCache()

        XCTAssertEqual(viewModel.display.displayedItems.count, 1)
        XCTAssertEqual(viewModel.display.recentlyAddedItems.count, 1)
        XCTAssertEqual(viewModel.display.homeContinueWatchingItems.count, 1)
        XCTAssertEqual(viewModel.display.featuredUpcomingItems.count, 1)
        XCTAssertEqual(viewModel.display.groupedItems.first?.1.count, 1)
        XCTAssertEqual(viewModel.display.pickOfTheDay.count, 1)
        XCTAssertEqual(viewModel.display.recommendations.count, 1)
        XCTAssertTrue(viewModel.display.recommendationsFetched)
    }

    func testTrimDisplayedPrefixReleasesOldestMetadata() throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "window", title: "Window", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let cache = DisplayCache()
        let metadata = MediaThumbnailMetadata(item: item)
        cache.displayedItems = Array(repeating: metadata, count: 5)

        let removed = cache.trimDisplayedPrefix(keeping: 3)

        XCTAssertEqual(removed, 2)
        XCTAssertEqual(cache.displayedItems.count, 3)
    }

    func testPaginationWindowOffsetsAccountForDroppedPages() {
        let pagination = PaginationState()
        pagination.droppedItemCount = 120

        XCTAssertEqual(pagination.forwardOffset(displayedCount: 200), 320)
        let previous = pagination.previousPageRequest()
        XCTAssertEqual(previous.offset, 70)
        XCTAssertEqual(previous.limit, 50)

        pagination.droppedItemCount = 20
        let firstPage = pagination.previousPageRequest()
        XCTAssertEqual(firstPage.offset, 0)
        XCTAssertEqual(firstPage.limit, 20)
    }

    func testApplyUpdateReplacesInAllLists() throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "a", title: "Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let cache = DisplayCache()
        let initial = MediaThumbnailMetadata(item: item)
        cache.displayedItems = [initial]
        cache.recentlyAddedItems = [initial]
        cache.homeContinueWatchingItems = [initial]
        cache.featuredUpcomingItems = [initial]
        cache.groupedItems = [("Group", [initial])]
        cache.pickOfTheDay = [initial]
        cache.recommendations = [initial]

        // Mutate and rebuild metadata.
        item.state = .completed
        item.syncCachedProperties()
        let updated = MediaThumbnailMetadata(item: item)

        cache.applyUpdate(updated, id: item.persistentModelID, animated: false)

        XCTAssertEqual(cache.displayedItems.first?.state, .completed)
        XCTAssertEqual(cache.recentlyAddedItems.first?.state, .completed)
        XCTAssertEqual(cache.homeContinueWatchingItems.first?.state, .completed)
        XCTAssertEqual(cache.featuredUpcomingItems.first?.state, .completed)
        XCTAssertEqual(cache.groupedItems.first?.1.first?.state, .completed)
        XCTAssertEqual(cache.pickOfTheDay.first?.state, .completed)
        XCTAssertEqual(cache.recommendations.first?.state, .completed)
    }

    func testApplyUpdateRemovesFromAllListsWhenNil() throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "a", title: "Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let cache = DisplayCache()
        let m = MediaThumbnailMetadata(item: item)
        cache.displayedItems = [m]
        cache.recentlyAddedItems = [m]
        cache.featuredUpcomingItems = [m]
        cache.groupedItems = [("G", [m])]

        cache.applyUpdate(nil, id: item.persistentModelID, animated: false)

        XCTAssertTrue(cache.displayedItems.isEmpty)
        XCTAssertTrue(cache.recentlyAddedItems.isEmpty)
        XCTAssertTrue(cache.featuredUpcomingItems.isEmpty)
        XCTAssertTrue(cache.groupedItems.first?.1.isEmpty ?? false)
    }

    func testApplyUpdateIsNoopForUnknownID() throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "a", title: "Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let cache = DisplayCache()
        let m = MediaThumbnailMetadata(item: item)
        cache.displayedItems = [m]

        // Build a metadata for a different (non-existent) item.
        let ghost = MediaItem(id: "ghost", title: "G", overview: "", type: .movie)
        let ghostMeta = MediaThumbnailMetadata(item: ghost)
        cache.applyUpdate(ghostMeta, id: ghost.persistentModelID, animated: false)

        // Original list is untouched.
        XCTAssertEqual(cache.displayedItems.count, 1)
        XCTAssertEqual(cache.displayedItems.first?.itemID, "a")
    }

}
