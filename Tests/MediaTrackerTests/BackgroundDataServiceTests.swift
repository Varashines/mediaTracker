import XCTest
import SwiftData
@testable import MediaTracker

final class BackgroundDataServiceTests: MTTestCase {
    @MainActor
    func makeContainer() -> ModelContainer {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self, NetworkEntity.self, GenreEntity.self, LanguageEntity.self, BadgeEntity.self, PersonImageEntity.self, StudioAliasEntity.self, SearchCacheEntity.self, ProviderEntity.self, WatchCycle.self, WatchEvent.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try! ModelContainer(for: schema, configurations: [config])
    }

    @MainActor
    func testCreateNewMovieItem() async throws {
        let container = makeContainer()
        let service = BackgroundDataService(modelContainer: container)

        let (id, isExisting) = await service.createNewMediaItem(
            uniqueID: "movie_1",
            tmdbID: 1,
            type: .movie,
            title: "Test Movie",
            overview: "A test movie",
            posterURL: nil,
            releaseDateString: "2026-05-01"
        )

        XCTAssertNotNil(id)
        XCTAssertFalse(isExisting)

        // Verify item was created with correct properties
        let context = container.mainContext
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == "movie_1" })
        let items = try context.fetch(descriptor)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.title, "Test Movie")
        XCTAssertEqual(items.first?.type, .movie)
    }

    @MainActor
    func testForceRefreshFillsMissingMoviePoster() async throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "movie_999991", title: "Poster Movie", overview: "", type: .movie)
        item.titleLogoURL = "https://example.test/logo.png"
        context.insert(item)
        try context.save()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        await APIClient.shared.configureForTesting(session: URLSession(configuration: sessionConfig))
        UserDefaults.standard.set("fake_tmdb_key", forKey: "tmdb_api_key")

        let json = """
        {
            "id": 999991,
            "title": "Poster Movie",
            "runtime": 100,
            "genres": [],
            "release_date": "2026-01-01",
            "backdrop_path": null,
            "poster_path": "/new-poster.jpg",
            "overview": "",
            "original_language": "en",
            "credits": {"cast": [], "crew": []},
            "production_companies": [],
            "external_ids": null
        }
        """
        var policies: [URLRequest.CachePolicy] = []
        MockURLProtocol.requestHandler = { request in
            policies.append(request.cachePolicy)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, json.data(using: .utf8))
        }

        let service = BackgroundDataService(modelContainer: container)
        let success = await service.refreshSingleItem(id: item.id, force: true)

        await APIClient.shared.configureForTesting(session: URLSession(configuration: .ephemeral))
        MockURLProtocol.requestHandler = nil
        UserDefaults.standard.removeObject(forKey: "tmdb_api_key")

        XCTAssertTrue(success)
        XCTAssertFalse(policies.isEmpty)
        XCTAssertTrue(policies.allSatisfy { $0 == .reloadIgnoringLocalCacheData })
        let refreshed = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(refreshed.posterURL, "https://image.tmdb.org/t/p/w780/new-poster.jpg")
    }

    @MainActor
    func testCreateNewTVShowItem() async throws {
        let container = makeContainer()
        let service = BackgroundDataService(modelContainer: container)

        let (id, isExisting) = await service.createNewMediaItem(
            uniqueID: "tv_1",
            tmdbID: 1,
            type: .tvShow,
            title: "Test Show",
            overview: "A test show",
            posterURL: nil,
            releaseDateString: nil
        )

        XCTAssertNotNil(id)
        XCTAssertFalse(isExisting)
        let tvCount = try container.mainContext.fetch(FetchDescriptor<MediaItem>()).count
        XCTAssertEqual(tvCount, 1)
    }

    @MainActor
    func testCreateDuplicateItemReturnsExisting() async throws {
        let container = makeContainer()
        let service = BackgroundDataService(modelContainer: container)

        let (id1, _) = await service.createNewMediaItem(
            uniqueID: "movie_1",
            tmdbID: 1,
            type: .movie,
            title: "First",
            overview: "",
            posterURL: nil,
            releaseDateString: nil
        )

        let (id2, isExisting2) = await service.createNewMediaItem(
            uniqueID: "movie_1",
            tmdbID: 1,
            type: .movie,
            title: "Duplicate",
            overview: "",
            posterURL: nil,
            releaseDateString: nil
        )

        XCTAssertEqual(id1, id2)
        XCTAssertTrue(isExisting2)
        let count = try container.mainContext.fetch(FetchDescriptor<MediaItem>()).count
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testDeleteMediaItem() async throws {
        let container = makeContainer()
        let context = container.mainContext
        let service = BackgroundDataService(modelContainer: container)

        let item = MediaItem(id: "delete_me", title: "To Delete", overview: "", type: .movie)
        context.insert(item)
        let cycle = WatchCycle(mediaID: item.id, kind: .movie, state: .completed, isComplete: true)
        context.insert(cycle)
        context.insert(WatchEvent(
            cycleID: cycle.id,
            mediaID: item.id,
            watchedAt: Date(),
            deduplicationKey: "delete-event"
        ))
        try context.save()

        let preDelete = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(preDelete.count, 1)

        await service.deleteMediaItem(id: "delete_me")

        // Verify deletion (may be async)
        let remaining = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertTrue(remaining.isEmpty || remaining.allSatisfy { $0.id != "delete_me" })
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchCycle>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchEvent>()).isEmpty)
    }

    @MainActor
    func testClearDatabaseDeletesWatchHistory() async throws {
        let container = makeContainer()
        let context = container.mainContext
        let service = BackgroundDataService(modelContainer: container)
        let item = MediaItem(id: "clear_me", title: "Clear", overview: "", type: .movie)
        context.insert(item)
        let cycle = WatchCycle(mediaID: item.id, kind: .movie, state: .completed, isComplete: true)
        context.insert(cycle)
        context.insert(WatchEvent(
            cycleID: cycle.id,
            mediaID: item.id,
            watchedAt: Date(),
            deduplicationKey: "clear-event"
        ))
        try context.save()

        await service.clearDatabase()

        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchCycle>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchEvent>()).isEmpty)
    }

    @MainActor
    func testDeleteNonexistentItemDoesNotCrash() async throws {
        let container = makeContainer()
        let service = BackgroundDataService(modelContainer: container)

        // Should not throw or crash
        await service.deleteMediaItem(id: "nonexistent")
    }
}
