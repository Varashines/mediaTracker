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
    func testRepairMissingArtworkFallsBackToImagesEndpoint() async throws {
        let container = makeContainer()
        let context = container.mainContext
        let item = MediaItem(id: "movie_999992", title: "Artwork Repair", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        await APIClient.shared.configureForTesting(session: URLSession(configuration: sessionConfig))
        UserDefaults.standard.set("fake_tmdb_key", forKey: "tmdb_api_key")

        let detailsJSON = """
        {
            "id": 999992,
            "title": "Artwork Repair",
            "runtime": 100,
            "genres": [],
            "release_date": "2026-01-01",
            "backdrop_path": null,
            "poster_path": null,
            "overview": "",
            "original_language": "en",
            "credits": {"cast": [], "crew": []},
            "production_companies": [],
            "external_ids": null
        }
        """
        let imagesJSON = """
        {
            "posters": [{"file_path": "/fallback-poster.jpg", "width": 500, "height": 750, "vote_average": 8}],
            "logos": [{"file_path": "/fallback-logo.svg", "width": 780, "height": 185}]
        }
        """
        var requestedImages = false
        MockURLProtocol.requestHandler = { request in
            let isImages = request.url?.path.contains("/images") == true
            requestedImages = requestedImages || isImages
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, (isImages ? imagesJSON : detailsJSON).data(using: .utf8))
        }

        let service = BackgroundDataService(modelContainer: container)
        // A scratch suite: the retry backoff otherwise outlives this process and
        // makes the next test run skip the title it repaired last time.
        let suiteName = "BackgroundDataServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let repaired = await service.repairMissingArtwork(
            backoff: ArtworkRepairBackoff(defaults: defaults)
        )

        await APIClient.shared.configureForTesting(session: URLSession(configuration: .ephemeral))
        MockURLProtocol.requestHandler = nil
        UserDefaults.standard.removeObject(forKey: "tmdb_api_key")

        XCTAssertEqual(repaired, 1)
        XCTAssertTrue(requestedImages)
        let refreshed = try XCTUnwrap(try context.fetch(FetchDescriptor<MediaItem>()).first)
        XCTAssertEqual(refreshed.posterURL, "https://image.tmdb.org/t/p/w780/fallback-poster.jpg")
        XCTAssertEqual(refreshed.titleLogoURL, "https://image.tmdb.org/t/p/w780/fallback-logo.svg")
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
