import XCTest
import SwiftData
@testable import MediaTracker

final class MediaFilterActorTests: MTTestCase {
    @MainActor
    func testHomeContinueWatchingSorting() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self, WatchEvent.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        
        let actor = MediaFilterActor(modelContainer: container)
        let now = Date()
        
        // Create 3 items
        // 1. Active, NEW, older interaction
        let item1 = MediaItem(id: "1", title: "Streaming Old", overview: "", type: .tvShow)
        item1.stateValue = "Active"
        item1.lastInteractionDate = Date().addingTimeInterval(-2000)
        item1.releaseDate = Date().addingTimeInterval(-100000) // Within 48h (NEW)
        context.insert(item1)
        
        // 2. Active, NOT NEW, newer interaction
        let item2 = MediaItem(id: "2", title: "Active New", overview: "", type: .tvShow)
        item2.stateValue = "Active"
        item2.lastInteractionDate = Date()
        item2.releaseDate = Date().addingTimeInterval(-20 * 86400) // Outside 14-day window
        context.insert(item2)
        
        // 3. Active, NEW, newest interaction
        let item3 = MediaItem(id: "3", title: "Streaming New", overview: "", type: .tvShow)
        item3.stateValue = "Active"
        item3.lastInteractionDate = Date().addingTimeInterval(2000)
        item3.releaseDate = Date().addingTimeInterval(-50000) // Within 48h (NEW)
        context.insert(item3)

        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: item1.id,
            episodeID: "1_1_1",
            watchedAt: now.addingTimeInterval(-2 * 3600),
            deduplicationKey: "test-1"
        ))
        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: item2.id,
            episodeID: "2_1_1",
            watchedAt: now.addingTimeInterval(-3600),
            deduplicationKey: "test-2"
        ))
        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: item3.id,
            episodeID: "3_1_1",
            watchedAt: now.addingTimeInterval(-600),
            deduplicationKey: "test-3"
        ))
        
        // Manual sync to ensure badges are set correctly by BadgeEngine
        item1.syncCachedProperties()
        item2.syncCachedProperties()
        item3.syncCachedProperties()
        
        try context.save()
        
        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil
        )
        
        let continueWatching = result.homeContinueWatching
        
        XCTAssertEqual(continueWatching.count, 3)
        
        // Expected order:
        // 1. Item 3 (NEW badge, newest actual watch)
        // 2. Item 1 (NEW badge, older actual watch)
        // 3. Item 2 (No NEW badge, middle actual watch)
        
        XCTAssertEqual(continueWatching[0].title, "Streaming New")
        XCTAssertEqual(continueWatching[1].title, "Streaming Old")
        XCTAssertEqual(continueWatching[2].title, "Active New")
    }

    @MainActor
    func testHomeContinueWatchingRequiresActualWatchActivity() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self, WatchEvent.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let staleInteraction = MediaItem(id: "stale", title: "Interaction Only", overview: "", type: .tvShow)
        staleInteraction.stateValue = MediaState.activeRaw
        staleInteraction.lastInteractionDate = Date()
        context.insert(staleInteraction)

        let actuallyWatched = MediaItem(id: "watched", title: "Actually Watched", overview: "", type: .tvShow)
        actuallyWatched.stateValue = MediaState.activeRaw
        actuallyWatched.lastInteractionDate = .distantPast
        context.insert(actuallyWatched)
        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: actuallyWatched.id,
            episodeID: "watched_1_1",
            watchedAt: Date().addingTimeInterval(-3600),
            deduplicationKey: "actual-watch"
        ))
        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil
        )

        XCTAssertEqual(result.homeContinueWatching.map(\.title), ["Actually Watched"])
    }

    /// A movie marked In Progress has no episode progress and no WatchEvent (nothing logs one),
    /// so it is judged by its own state date. A show in the same shape keeps requiring an
    /// actual watch — it has episode progress to speak for it.
    @MainActor
    func testHomeContinueWatchingIncludesActiveMovieWithoutWatchEvent() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self, WatchEvent.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let movie = MediaItem(id: "movie_1430077", title: "Hokum", overview: "", type: .movie)
        movie.stateValue = MediaState.activeRaw
        movie.lastInteractionDate = Date()
        movie.lastStateChangeDate = Date().addingTimeInterval(-.days30 * 2)
        context.insert(movie)

        let show = MediaItem(id: "tv_9", title: "Show", overview: "", type: .tvShow)
        show.stateValue = MediaState.activeRaw
        show.lastInteractionDate = Date()
        show.lastStateChangeDate = Date()
        context.insert(show)
        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil
        )

        XCTAssertEqual(result.homeContinueWatching.map(\.title), ["Hokum"])
    }

    @MainActor
    func testHomeExcludesSoftDeletedItemsFromEveryCandidateBranch() async throws {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            WatchEvent.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)
        let now = Date()

        let deletedRecent = MediaItem(id: "deleted_recent", title: "Deleted Recent", overview: "", type: .movie)
        deletedRecent.stateValue = MediaState.wishlistRaw
        deletedRecent.dateAdded = now
        deletedRecent.isSoftDeleted = true
        context.insert(deletedRecent)

        let deletedActive = MediaItem(id: "deleted_active", title: "Deleted Active", overview: "", type: .movie)
        deletedActive.stateValue = MediaState.activeRaw
        deletedActive.lastInteractionDate = now
        deletedActive.isSoftDeleted = true
        context.insert(deletedActive)

        let deletedStreaming = MediaItem(id: "deleted_streaming", title: "Deleted Streaming", overview: "", type: .tvShow)
        deletedStreaming.stateValue = MediaState.wishlistRaw
        deletedStreaming.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
        deletedStreaming.cachedNextAiringDate = now.addingTimeInterval(.days7)
        deletedStreaming.isSoftDeleted = true
        context.insert(deletedStreaming)

        let liveRecent = MediaItem(id: "live_recent", title: "Live Recent", overview: "", type: .movie)
        liveRecent.stateValue = MediaState.wishlistRaw
        liveRecent.dateAdded = now.addingTimeInterval(-60)
        context.insert(liveRecent)
        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: []
        )

        XCTAssertEqual(result.recentlyAdded.map(\.itemID), [liveRecent.id])
        XCTAssertFalse(result.homeContinueWatching.contains { $0.itemID == deletedActive.id })
        XCTAssertFalse(result.grouped.flatMap(\.1).contains { $0.itemID == deletedStreaming.id })
    }

    @MainActor
    func testHomeEligibleItemIsNotHiddenByFormerCandidateCap() async throws {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            WatchEvent.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        for i in 0..<2_050 {
            let item = MediaItem(id: "stale_\(i)", title: "Stale \(i)", overview: "", type: .tvShow)
            item.stateValue = MediaState.activeRaw
            item.lastInteractionDate = .distantPast
            context.insert(item)
            if i % 250 == 0 { try context.save() }
        }
        let eligible = MediaItem(id: "eligible", title: "Eligible Movie", overview: "", type: .movie)
        eligible.stateValue = MediaState.activeRaw
        eligible.lastInteractionDate = Date()
        context.insert(eligible)
        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: []
        )

        XCTAssertEqual(result.homeContinueWatching.map(\.itemID), [eligible.id])
    }

    @MainActor
    func testHomeContinueWatchingPremieredItems() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext

        let actor = MediaFilterActor(modelContainer: container)
        let now = Date()

        // 1. Newly premiered TV show: Wishlist, 0 episodes watched, episode 1 aired 2 days ago, episode 2 in 5 days
        let tvShow = MediaItem(id: "tv1", title: "Premiered Show", overview: "", type: .tvShow)
        tvShow.stateValue = MediaState.wishlistRaw
        tvShow.releaseDate = now.addingTimeInterval(-2 * .secondsInDay)
        tvShow.cachedNextAiringDate = now.addingTimeInterval(5 * .secondsInDay) // Episode 2
        tvShow.remainingEpisodesCount = 1
        tvShow.storedProgress = 0
        tvShow.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
        tvShow.storedSmartBadgeIsSparkle = true
        tvShow.lastInteractionDate = now.addingTimeInterval(-2 * .secondsInDay)
        context.insert(tvShow)

        // 2. Newly premiered Movie: Wishlist, release date 1 day ago
        let movie = MediaItem(id: "m1", title: "Premiered Movie", overview: "", type: .movie)
        movie.stateValue = MediaState.wishlistRaw
        movie.releaseDate = now.addingTimeInterval(-1 * .secondsInDay)
        movie.cachedNextAiringDate = now.addingTimeInterval(-1 * .secondsInDay)
        movie.storedProgress = 0
        movie.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
        movie.storedSmartBadgeIsSparkle = true
        movie.lastInteractionDate = now.addingTimeInterval(-1 * .secondsInDay)
        context.insert(movie)

        // 3. TV show that is genuinely caught up: watched episode 1, remainingEpisodesCount = 0, episode 2 in 5 days
        let caughtUpShow = MediaItem(id: "tv2", title: "Caught Up Show", overview: "", type: .tvShow)
        caughtUpShow.stateValue = MediaState.activeRaw
        caughtUpShow.cachedNextAiringDate = now.addingTimeInterval(5 * .secondsInDay)
        caughtUpShow.remainingEpisodesCount = 0
        caughtUpShow.storedProgress = 0.5
        caughtUpShow.lastInteractionDate = now
        context.insert(caughtUpShow)

        // 4. Movie released 6 days ago (> 5 days cutoff) — should not be in Continue Watching
        let olderMovie = MediaItem(id: "m2", title: "Older Movie", overview: "", type: .movie)
        olderMovie.stateValue = MediaState.wishlistRaw
        olderMovie.releaseDate = now.addingTimeInterval(-6 * .secondsInDay)
        olderMovie.cachedNextAiringDate = now.addingTimeInterval(-6 * .secondsInDay)
        olderMovie.storedProgress = 0
        olderMovie.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
        olderMovie.storedSmartBadgeIsSparkle = true
        olderMovie.lastInteractionDate = now.addingTimeInterval(-6 * .secondsInDay)
        context.insert(olderMovie)

        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil
        )

        let continueWatching = result.homeContinueWatching
        let titles = continueWatching.map { $0.title }

        XCTAssertTrue(titles.contains("Premiered Show"), "Newly premiered TV show must appear in Continue Watching")
        XCTAssertTrue(titles.contains("Premiered Movie"), "Newly premiered movie must appear in Continue Watching")
        XCTAssertFalse(titles.contains("Caught Up Show"), "Genuinely caught up show should not appear in Continue Watching")
        XCTAssertFalse(titles.contains("Older Movie"), "Movie released > 5 days ago should not appear in Continue Watching")
    }

    @MainActor
    func testHomeContinueWatchingPremieredShowNotTruncatedByUpcomingPremieres() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext

        let actor = MediaFilterActor(modelContainer: container)
        let now = Date()

        // Insert 45 upcoming future titles with PREMIERE badge that were added/interacted with 10 days ago
        for i in 1...45 {
            let futureShow = MediaItem(id: "future_\(i)", title: "Future Title \(i)", overview: "", type: .tvShow)
            futureShow.stateValue = MediaState.wishlistRaw
            futureShow.cachedNextAiringDate = now.addingTimeInterval(Double(i + 10) * .secondsInDay)
            futureShow.releaseDate = now.addingTimeInterval(Double(i + 10) * .secondsInDay)
            futureShow.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
            futureShow.storedSmartBadgeIsSparkle = true
            futureShow.lastInteractionDate = now.addingTimeInterval(-10 * .secondsInDay)
            futureShow.storedIsUpcoming = true
            context.insert(futureShow)
        }

        // Insert "Crew Girl" case: Added 60 days ago, released today 5 hours ago
        let crewGirl = MediaItem(id: "crew_girl", title: "Crew Girl", overview: "", type: .tvShow)
        crewGirl.stateValue = MediaState.wishlistRaw
        crewGirl.cachedNextAiringDate = now.addingTimeInterval(-5 * 3600) // Released 5 hours ago
        crewGirl.releaseDate = now.addingTimeInterval(-5 * 3600)
        crewGirl.remainingEpisodesCount = 8
        crewGirl.storedProgress = 0
        crewGirl.storedSmartBadgeLabel = SmartBadge.premiere.rawValue
        crewGirl.storedSmartBadgeIsSparkle = true
        crewGirl.storedIsUpcoming = false
        crewGirl.lastInteractionDate = now.addingTimeInterval(-60 * .secondsInDay) // Added 60 days ago
        context.insert(crewGirl)

        try context.save()

        let result = try await actor.filterAndSort(
            category: .home,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil
        )

        let continueWatching = result.homeContinueWatching
        let titles = continueWatching.map { $0.title }

        XCTAssertTrue(titles.contains("Crew Girl"), "Crew Girl must appear in Continue Watching despite 45 newer future upcoming titles")
    }

    @MainActor
    func testFetchCalendarDataLazyLoading() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        
        let actor = CalendarFilterActor(modelContainer: container)
        
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let components = calendar.dateComponents([.year, .month], from: today)
        let firstOfMonth = calendar.date(from: components)!
        
        // Item in current month
        let item1 = MediaItem(id: "1", title: "Current Month", overview: "", type: .movie)
        item1.cachedNextAiringDate = firstOfMonth.addingTimeInterval(86400) // 2nd of month
        context.insert(item1)
        
        // Item in next month
        let nextMonth = calendar.date(byAdding: .month, value: 1, to: firstOfMonth)!
        let item2 = MediaItem(id: "2", title: "Next Month", overview: "", type: .movie)
        item2.cachedNextAiringDate = nextMonth.addingTimeInterval(86400)
        context.insert(item2)
        
        try context.save()
        
        // Fetch current month
        let result = try await actor.fetchCalendarData(for: firstOfMonth)
        
        // Check current month results
        XCTAssertTrue(result.days.values.flatMap { $0.items }.contains { $0.metadata.title == "Current Month" })
        XCTAssertFalse(result.days.values.flatMap { $0.items }.contains { $0.metadata.title == "Next Month" })
        
        // Fetch next month
        let resultNext = try await actor.fetchCalendarData(for: nextMonth)
        XCTAssertTrue(resultNext.days.values.flatMap { $0.items }.contains { $0.metadata.title == "Next Month" })
        XCTAssertFalse(resultNext.days.values.flatMap { $0.items }.contains { $0.metadata.title == "Current Month" })
    }

    @MainActor
    func testEpisodeGrouping() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = CalendarFilterActor(modelContainer: container)
        
        let calendar = Calendar.current
        let firstOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))!
        let airDate = calendar.date(byAdding: .day, value: 5, to: firstOfMonth)!
        
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let airDateString = formatter.string(from: airDate)

        let show = MediaItem(id: "100", title: "Binge Show", overview: "", type: .tvShow)
        context.insert(show)
        let tvDetails = TVShowDetails(tmdbID: 100)
        tvDetails.item = show
        context.insert(tvDetails)
        let season = TVSeason(seasonNumber: 1, name: "Season 1", episodeCount: 10, showID: 100)
        season.tvShowDetails = tvDetails
        context.insert(season)
        
        let ep1 = TVEpisode(episodeNumber: 1, seasonNumber: 1, name: "Ep 1", overview: "", airDate: airDateString)
        ep1.season = season
        ep1.airDateValue = airDate
        context.insert(ep1)
        let ep2 = TVEpisode(episodeNumber: 2, seasonNumber: 1, name: "Ep 2", overview: "", airDate: airDateString)
        ep2.season = season
        ep2.airDateValue = airDate
        context.insert(ep2)
        
        try context.save()
        
        let result = try await actor.fetchCalendarData(for: firstOfMonth)
        
        // Should have 1 entry for the show on that day
        let day = calendar.startOfDay(for: airDate)
        let dayItems = result.days[day]?.items ?? []
        
        XCTAssertEqual(dayItems.count, 1)
        XCTAssertEqual(dayItems.first?.releaseContext, "S1 E1, E2")
    }

    @MainActor
    func testFetchMetadataIfMatchesReturnsItem() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let item = MediaItem(id: "1", title: "Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        let meta = try await actor.fetchMetadataIfMatches(for: item.persistentModelID, category: .all, searchText: "")

        XCTAssertNotNil(meta)
        XCTAssertEqual(meta?.title, "Test")
    }

    @MainActor
    func testFetchMetadataIfMatchesReturnsNilForNoMatch() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let item = MediaItem(id: "1", title: "Test", overview: "", type: .movie)
        context.insert(item)
        try context.save()

        // Search for something that doesn't match
        let meta = try await actor.fetchMetadataIfMatches(for: item.persistentModelID, category: .all, searchText: "nonexistent")

        XCTAssertNil(meta)
    }

    @MainActor
    func testToMetadataProducesCorrectMapping() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext

        let item = MediaItem(id: "1", title: "Test Movie", overview: "An overview", type: .movie)
        item.stateValue = "Completed"
        item.storedProgress = 1.0
        item.storedSmartBadgeLabel = "NEW"
        item.storedSmartBadgeIsSparkle = true
        item.cachedGenres = ["Action"]
        context.insert(item)
        try context.save()

        let meta = MediaThumbnailMetadata(item: item)

        XCTAssertEqual(meta.title, "Test Movie")
        XCTAssertEqual(meta.state, .completed)
        XCTAssertEqual(meta.progress, 1.0)
        XCTAssertEqual(meta.smartBadgeLabel, "NEW")
        XCTAssertEqual(meta.genres, ["Action"])
    }

    @MainActor
    func testOnThisWeekFiltering() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let calendar = Calendar.current
        let today = Date()
        let todayMD = calendar.dateComponents([.month, .day], from: today)
        let currentYear = calendar.component(.year, from: today)

        // Item from previous year, same month+day as today — should match
        let matchItem = MediaItem(id: "1", title: "Last Year Today", overview: "", type: .movie)
        matchItem.releaseDate = calendar.date(from: DateComponents(year: currentYear - 1, month: todayMD.month!, day: todayMD.day!))!
        context.insert(matchItem)

        // Item from 2 years ago, same month+day — should match
        let matchItem2 = MediaItem(id: "2", title: "Two Years Ago", overview: "", type: .tvShow)
        matchItem2.releaseDate = calendar.date(from: DateComponents(year: currentYear - 2, month: todayMD.month!, day: todayMD.day!))!
        context.insert(matchItem2)

        // Item from current year, same month+day — should be excluded
        let currentYearItem = MediaItem(id: "3", title: "This Year", overview: "", type: .movie)
        currentYearItem.releaseDate = calendar.date(from: DateComponents(year: currentYear, month: todayMD.month!, day: todayMD.day!))!
        context.insert(currentYearItem)

        // Item from previous year, different month+day — should be excluded
        let noMatchItem = MediaItem(id: "4", title: "Wrong Day", overview: "", type: .movie)
        noMatchItem.releaseDate = calendar.date(from: DateComponents(year: currentYear - 1, month: 1, day: 15))!
        context.insert(noMatchItem)

        // Nil releaseDate — must be excluded
        let noDate = MediaItem(id: "5", title: "No Date", overview: "", type: .movie)
        context.insert(noDate)

        try context.save()

        let result = try await actor.filterAndSort(
            category: .onThisWeek,
            searchText: "",
            sortOrder: .newestRelease,
            network: [],
            language: []
        )

        let titles = result.displayed.map(\.title)
        XCTAssertTrue(titles.contains("Last Year Today"))
        XCTAssertTrue(titles.contains("Two Years Ago"))
        XCTAssertFalse(titles.contains("This Year"), "Current year should be excluded")
        XCTAssertFalse(titles.contains("Wrong Day"), "Different month+day should be excluded")
        XCTAssertFalse(titles.contains("No Date"))
        XCTAssertEqual(result.totalCount, 2)
    }

    @MainActor
    func testOnThisWeekMultipleDays() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let calendar = Calendar.current
        let today = Date()
        let currentYear = calendar.component(.year, from: today)
        let startOfWeek = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: today))!

        // Create items on each day of the week, from previous years
        for offset in 0..<7 {
            let dayDate = calendar.date(byAdding: .day, value: offset, to: startOfWeek)!
            let md = calendar.dateComponents([.month, .day], from: dayDate)
            let item = MediaItem(id: "\(offset + 10)", title: "Day \(offset)", overview: "", type: .movie)
            item.releaseDate = calendar.date(from: DateComponents(year: currentYear - 5, month: md.month!, day: md.day!))!
            context.insert(item)
        }

        try context.save()

        let result = try await actor.filterAndSort(
            category: .onThisWeek,
            searchText: "",
            sortOrder: .newestRelease,
            network: [],
            language: []
        )

        XCTAssertEqual(result.totalCount, 7, "Should include all 7 days of the week from previous years")
        let resultTitles = result.displayed.map(\.title)
        XCTAssertTrue(resultTitles.contains("Day 0"))
        XCTAssertTrue(resultTitles.contains("Day 6"))
    }

    @MainActor
    func testOnThisWeekBoundaryExcludesPrevWeek() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let calendar = Calendar.current
        let today = Date()
        let currentYear = calendar.component(.year, from: today)
        let startOfWeek = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: today))!

        // Day before this week starts (outside week range), previous year
        let beforeWeek = calendar.date(byAdding: .day, value: -1, to: startOfWeek)!
        let beforeMD = calendar.dateComponents([.month, .day], from: beforeWeek)
        let outsideItem = MediaItem(id: "30", title: "Before Week", overview: "", type: .movie)
        outsideItem.releaseDate = calendar.date(from: DateComponents(year: currentYear - 1, month: beforeMD.month!, day: beforeMD.day!))!
        context.insert(outsideItem)

        // First day of this week, previous year
        let firstDayMD = calendar.dateComponents([.month, .day], from: startOfWeek)
        let insideItem = MediaItem(id: "31", title: "First Day Week", overview: "", type: .movie)
        insideItem.releaseDate = calendar.date(from: DateComponents(year: currentYear - 1, month: firstDayMD.month!, day: firstDayMD.day!))!
        context.insert(insideItem)

        try context.save()

        let result = try await actor.filterAndSort(
            category: .onThisWeek,
            searchText: "",
            sortOrder: .newestRelease,
            network: [],
            language: []
        )

        let titles = result.displayed.map(\.title)
        XCTAssertFalse(titles.contains("Before Week"), "Day before week range should be excluded")
        XCTAssertTrue(titles.contains("First Day Week"), "First day of week range should be included")
    }

    @MainActor
    func testOnThisWeekExcludesCurrentYear() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let calendar = Calendar.current
        let today = Date()
        let currentYear = calendar.component(.year, from: today)
        let todayMD = calendar.dateComponents([.month, .day], from: today)

        // Current year, matching day — should be excluded
        let currentItem = MediaItem(id: "40", title: "Current Year Match", overview: "", type: .movie)
        currentItem.releaseDate = calendar.date(from: DateComponents(year: currentYear, month: todayMD.month!, day: todayMD.day!))!
        context.insert(currentItem)

        // Previous year, matching day — should be included
        let prevItem = MediaItem(id: "41", title: "Previous Year Match", overview: "", type: .movie)
        prevItem.releaseDate = calendar.date(from: DateComponents(year: currentYear - 3, month: todayMD.month!, day: todayMD.day!))!
        context.insert(prevItem)

        try context.save()

        let result = try await actor.filterAndSort(
            category: .onThisWeek,
            searchText: "",
            sortOrder: .newestRelease,
            network: [],
            language: []
        )

        let titles = result.displayed.map(\.title)
        XCTAssertFalse(titles.contains("Current Year Match"), "Same year should be excluded")
        XCTAssertTrue(titles.contains("Previous Year Match"), "Previous year should be included")
    }

    @MainActor
    func testSameWeekHelper() {
        let calendar = Calendar.current
        let today = Date()
        let currentYear = calendar.component(.year, from: today)
        let todayMD = calendar.dateComponents([.month, .day], from: today)
        let startOfWeek = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: today))!

        // Same date = same week (different year)
        let prevYearSameDay = calendar.date(from: DateComponents(year: currentYear - 1, month: todayMD.month!, day: todayMD.day!))!
        XCTAssertTrue(DateUtils.sameWeek(prevYearSameDay, today))

        // Day within this week's range, different year = same week
        let startMD = calendar.dateComponents([.month, .day], from: startOfWeek)
        let prevYearWeekStart = calendar.date(from: DateComponents(year: currentYear - 2, month: startMD.month!, day: startMD.day!))!
        XCTAssertTrue(DateUtils.sameWeek(prevYearWeekStart, today))

        // Same year = NOT same week (excluded)
        let thisYearDate = calendar.date(from: DateComponents(year: currentYear, month: todayMD.month!, day: todayMD.day!))!
        XCTAssertFalse(DateUtils.sameWeek(thisYearDate, today))

        // Day outside this week's range = NOT same week
        let outsideMD = calendar.date(byAdding: .day, value: -1, to: startOfWeek)!
        let outsideDateMD = calendar.dateComponents([.month, .day], from: outsideMD)
        let prevYearOutside = calendar.date(from: DateComponents(year: currentYear - 1, month: outsideDateMD.month!, day: outsideDateMD.day!))!
        XCTAssertFalse(DateUtils.sameWeek(prevYearOutside, today))
    }

    @MainActor
    func testWeekdayGroupingSortOrder() {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d"

        let calendar = Calendar.current
        let today = Date()
        let startOfWeek = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: today))!

        let mondayStr = formatter.string(from: startOfWeek)
        let tuesdayStr = formatter.string(from: calendar.date(byAdding: .day, value: 1, to: startOfWeek)!)
        let thursdayStr = formatter.string(from: calendar.date(byAdding: .day, value: 3, to: startOfWeek)!)

        let keys = [thursdayStr, mondayStr, tuesdayStr]
        let sorted = keys.sorted { lhs, rhs in
            let lhsDate = formatter.date(from: lhs) ?? Date.distantPast
            let rhsDate = formatter.date(from: rhs) ?? Date.distantPast
            return calendar.compare(lhsDate, to: rhsDate, toGranularity: .day) == .orderedAscending
        }

        XCTAssertEqual(sorted[0], mondayStr, "Monday should sort first")
        XCTAssertEqual(sorted[1], tuesdayStr, "Tuesday should sort second")
        XCTAssertEqual(sorted[2], thursdayStr, "Thursday should sort last")
    }

    @MainActor
    func testDayOfWeekGrouping() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: Date())
        let startOfWeek = calendar.date(from: calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: Date()))!

        // Items on Monday, Tuesday, Thursday of the week in a previous year
        let mondayDate = startOfWeek
        let tuesdayDate = calendar.date(byAdding: .day, value: 1, to: startOfWeek)!
        let thursdayDate = calendar.date(byAdding: .day, value: 3, to: startOfWeek)!

        func makeItem(_ id: String, _ title: String, _ date: Date) -> MediaItem {
            let md = calendar.dateComponents([.month, .day], from: date)
            let item = MediaItem(id: id, title: title, overview: "", type: .movie)
            item.releaseDate = calendar.date(from: DateComponents(year: currentYear - 1, month: md.month!, day: md.day!))!
            return item
        }

        // Insert in shuffled order to verify chronological sorting
        context.insert(makeItem("3", "Thursday Item", thursdayDate))
        context.insert(makeItem("1", "Monday Item", mondayDate))
        context.insert(makeItem("2", "Tuesday Item", tuesdayDate))
        try context.save()

        let result = try await actor.filterAndSort(
            category: .all,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            groupBy: .dayOfWeek
        )

        XCTAssertEqual(result.grouped.count, 3, "Should have 3 weekday groups")
        let mondayKey = DateUtils.weekdayDisplayString(for: mondayDate)
        let tuesdayKey = DateUtils.weekdayDisplayString(for: tuesdayDate)
        let thursdayKey = DateUtils.weekdayDisplayString(for: thursdayDate)

        XCTAssertEqual(result.grouped[0].0, mondayKey, "Monday should be first")
        XCTAssertEqual(result.grouped[1].0, tuesdayKey, "Tuesday should be second")
        XCTAssertEqual(result.grouped[2].0, thursdayKey, "Thursday should be last")
    }

    @MainActor
    func testSearchCandidatePrefilterPreservesFuzzyAndORFallbackMatches() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let fuzzy = MediaItem(id: "movie_fuzzy", title: "Interstellar", overview: "", type: .movie)
        fuzzy.searchableText = "interstellar"
        context.insert(fuzzy)
        let fallback = MediaItem(id: "movie_fallback", title: "Action Hero", overview: "", type: .movie)
        fallback.searchableText = "action hero"
        context.insert(fallback)
        try context.save()

        let fuzzyResult = try await actor.filterAndSort(
            category: .all, searchText: "interstelar", sortOrder: .alphabetical, network: [], language: []
        )
        XCTAssertEqual(fuzzyResult.displayed.map(\.itemID), [fuzzy.id])

        let fallbackResult = try await actor.filterAndSort(
            category: .all, searchText: "action zzzz", sortOrder: .alphabetical, network: [], language: []
        )
        XCTAssertEqual(fallbackResult.displayed.map(\.itemID), [fallback.id])
    }

    @MainActor
    func testIndexedFacetPathMatchesFallbackResultsAndOrdering() async throws {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            MediaFacetIndex.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)
        let now = Date()

        for index in 0..<20 {
            let item = MediaItem(id: String(format: "movie_%02d", index), title: "Title \(index % 4)", overview: "", type: .movie)
            item.cachedLanguage = "en"
            item.cachedNetwork = "Selected"
            item.dateAdded = now.addingTimeInterval(-Double(index % 5) * .days1)
            item.releaseDate = now.addingTimeInterval(-Double(index % 7) * .days1)
            item.lastInteractionDate = now.addingTimeInterval(-Double(index % 3) * .days1)
            context.insert(item)
            context.insert(MediaFacetIndex(mediaItemID: item.id, kind: .network, key: "selected"))
        }
        try context.save()
        let indexDescriptor = FetchDescriptor<MediaFacetIndex>(predicate: #Predicate { $0.kind == "network" })
        XCTAssertEqual(try context.fetch(indexDescriptor).count, 20)

        for sortOrder in [SortOrder.alphabetical, .newestRelease, .recentlyAdded, .recentInteraction] {
            let indexed = try await actor.filterAndSort(
                category: .all, searchText: "", sortOrder: sortOrder,
                network: ["Selected"], language: [], limit: 20
            )
            let fallback = try await actor.filterAndSort(
                category: .all, searchText: "", sortOrder: sortOrder,
                network: [], language: ["en"], limit: 20
            )
            XCTAssertEqual(indexed.displayed.map(\.itemID), fallback.displayed.map(\.itemID), sortOrder.rawValue)
            XCTAssertEqual(indexed.totalCount, 20, sortOrder.rawValue)
        }
    }

    @MainActor
    func testRefinementReturnsCompleteResultsAndPagesBeyondFormerCap() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        // Alphabetically these sort before every match, placing all matches beyond
        // the former 2,000-candidate cutoff.
        for i in 0..<2_050 {
            let item = MediaItem(id: "other_\(i)", title: String(format: "Other %04d", i), overview: "", type: .tvShow)
            item.stateValue = MediaState.activeRaw
            context.insert(item)
            if i % 250 == 0 { try context.save() }
        }
        for i in 0..<45 {
            let item = MediaItem(id: String(format: "match_%03d", i), title: String(format: "Rare Needle %03d", i), overview: "", type: .tvShow)
            item.stateValue = MediaState.activeRaw
            context.insert(item)
        }
        try context.save()

        let firstPage = try await actor.filterAndSort(
            category: .all,
            searchText: "rare needle",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            limit: 40,
            offset: 0,
            libraryVersion: 1
        )
        XCTAssertEqual(firstPage.totalCount, 45)
        XCTAssertEqual(firstPage.displayed.count, 40)
        XCTAssertEqual(firstPage.displayed.first?.title, "Rare Needle 000")
        XCTAssertEqual(firstPage.displayed.last?.title, "Rare Needle 039")

        let secondPage = try await actor.filterAndSort(
            category: .all,
            searchText: "rare needle",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            limit: 40,
            offset: 40,
            pageOnly: true,
            libraryVersion: 1
        )
        XCTAssertEqual(secondPage.totalCount, 45)
        XCTAssertEqual(secondPage.displayed.map(\.title), (40..<45).map { String(format: "Rare Needle %03d", $0) })
    }

    @MainActor
    func testGroupedResultsAreCachedPerLibraryVersion() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        let alpha = MediaItem(id: "movie_1", title: "Alpha Drama", overview: "", type: .movie)
        alpha.cachedGenres = ["Drama"]
        context.insert(alpha)
        let beta = MediaItem(id: "movie_2", title: "Beta Comedy", overview: "", type: .movie)
        beta.cachedGenres = ["Comedy"]
        context.insert(beta)
        try context.save()

        func grouped(at version: Int) async throws -> PaginatedResult {
            try await actor.filterAndSort(
                category: .all,
                searchText: "",
                sortOrder: .alphabetical,
                network: [],
                language: [],
                groupBy: .genre,
                libraryVersion: version
            )
        }

        let first = try await grouped(at: 1)
        XCTAssertEqual(first.grouped.map(\.0), ["Comedy", "Drama"])
        XCTAssertEqual(first.totalCount, 2)

        // A grouped visit ignores `fetchLimit`, so its payload is cached against
        // the library token. Same token ⇒ the cached groups are reused even though
        // the store changed underneath; a new token re-runs the scan.
        let gamma = MediaItem(id: "movie_3", title: "Gamma Horror", overview: "", type: .movie)
        gamma.cachedGenres = ["Horror"]
        context.insert(gamma)
        try context.save()

        let cached = try await grouped(at: 1)
        XCTAssertEqual(cached.totalCount, 2, "same library version must reuse the cached payload")
        XCTAssertEqual(cached.grouped.map(\.0), ["Comedy", "Drama"])

        let refreshed = try await grouped(at: 2)
        XCTAssertEqual(refreshed.totalCount, 3, "a new library version must re-run the grouped scan")
        XCTAssertEqual(refreshed.grouped.map(\.0), ["Comedy", "Drama", "Horror"])
    }

    @MainActor
    func testGroupedLoadMoreSlicesCachedOrderWithoutRegrouping() async throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let actor = MediaFilterActor(modelContainer: container)

        for index in 0..<5 {
            let item = MediaItem(
                id: "movie_\(index)",
                title: String(format: "Title %02d", index),
                overview: "",
                type: .movie
            )
            item.cachedGenres = [index.isMultiple(of: 2) ? "Drama" : "Comedy"]
            context.insert(item)
        }
        try context.save()

        let full = try await actor.filterAndSort(
            category: .all,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            groupBy: .genre,
            limit: 2,
            offset: 0,
            libraryVersion: 7
        )
        XCTAssertEqual(full.displayed.map(\.title), ["Title 00", "Title 01", "Title 02", "Title 03", "Title 04"])
        XCTAssertEqual(full.grouped.map(\.0), ["Comedy", "Drama"])

        let page = try await actor.filterAndSort(
            category: .all,
            searchText: "",
            sortOrder: .alphabetical,
            network: [],
            language: [],
            groupBy: .genre,
            limit: 2,
            offset: 2,
            pageOnly: true,
            libraryVersion: 7
        )
        XCTAssertEqual(page.displayed.map(\.title), ["Title 02", "Title 03"])
        XCTAssertTrue(page.grouped.isEmpty, "Load More only consumes displayed")
        XCTAssertEqual(page.totalCount, 5)
    }
}
