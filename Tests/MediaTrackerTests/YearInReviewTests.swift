import XCTest
import SwiftData
@testable import MediaTracker

final class YearInReviewTests: MTTestCase {
    private func makeContainer() throws -> (container: ModelContainer, directory: URL) {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self,
            MediaCollection.self, StudioAliasEntity.self,
            WatchCycle.self, WatchEvent.self
        ])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaTracker-YearReview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = ModelConfiguration(url: directory.appendingPathComponent("review.sqlite"))
        do {
            return (try ModelContainer(for: schema, configurations: [config]), directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    @MainActor
    private func makeItem(id: String, title: String, type: MediaType, releaseDate: Date?, state: String) -> MediaItem {
        let item = MediaItem(id: id, title: title, overview: "", type: type)
        item.releaseDate = releaseDate
        item.stateValue = state
        return item
    }

    @MainActor
    private func makeEpisode(showID: Int, watchedAt: Date, runtime: Int, episodeNumber: Int = 1, airDate: Date? = nil) -> TVEpisode {
        let episode = TVEpisode(
            episodeNumber: episodeNumber, seasonNumber: 1,
            name: "Ep", overview: "",
            runtime: runtime, isWatched: true, showID: showID
        )
        episode.watchedDate = watchedAt
        episode.airDateValue = airDate ?? watchedAt
        return episode
    }

    @MainActor
    func testReleased2026AndWatchedOnly() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let in2026 = makeItem(id: "movie_1", title: "2026 Flick", type: .movie, releaseDate: date(2026, 1, 15), state: "Completed")
        let old = makeItem(id: "movie_2", title: "2025 Flick", type: .movie, releaseDate: date(2025, 1, 15), state: "Completed")
        let unwatched = makeItem(id: "movie_3", title: "Unwatched", type: .movie, releaseDate: date(2026, 2, 1), state: "Wishlist")
        let noDate = makeItem(id: "movie_4", title: "No Date", type: .movie, releaseDate: nil, state: "Completed")
        // Pin completion to 2026 instead of relying on the day the test runs.
        in2026.lastStateChangeDate = date(2026, 6, 1)
        old.lastStateChangeDate = date(2026, 6, 1)
        noDate.lastStateChangeDate = date(2026, 6, 1)
        context.insert(in2026)
        context.insert(old)
        context.insert(unwatched)
        context.insert(noDate)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        let allTitles = review.titlesByDay.values.flatMap { $0 }.map(\.title)
        XCTAssertTrue(allTitles.contains("2026 Flick"))
        XCTAssertTrue(allTitles.contains("2025 Flick")) // completed this year
        XCTAssertFalse(allTitles.contains("Unwatched"))
        XCTAssertTrue(allTitles.contains("No Date"))    // release date irrelevant
    }

    @MainActor
    func testTVShowsWatched2026AppearInTitlesByDay() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_100", title: "2026 Show", type: .tvShow, releaseDate: date(2026, 3, 1), state: "Active")
        context.insert(show)
        context.insert(makeEpisode(showID: 100, watchedAt: date(2026, 3, 10), runtime: 45))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        let titles = review.titlesByDay[Calendar.current.startOfDay(for: date(2026, 3, 10))] ?? []
        XCTAssertEqual(titles.map(\.title), ["2026 Show"])
    }

    @MainActor
    func testRewatchesAreAggregatedAtTitleLevel() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_101", title: "Rewatched Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Completed")
        context.insert(show)
        context.insert(WatchCycle(
            mediaID: show.id,
            kind: .tvShow,
            startedAt: date(2026, 1, 2),
            completedAt: date(2026, 2, 1),
            state: .completed
        ))
        context.insert(WatchCycle(
            mediaID: show.id,
            kind: .tvShow,
            startedAt: date(2026, 3, 1),
            completedAt: date(2026, 3, 10),
            state: .completed,
            isRewatch: true
        ))
        context.insert(WatchCycle(
            mediaID: show.id,
            kind: .tvShow,
            startedAt: date(2026, 4, 1),
            completedAt: date(2026, 4, 10),
            state: .completed,
            isRewatch: true
        ))
        context.insert(WatchCycle(
            mediaID: show.id,
            kind: .tvShow,
            startedAt: date(2026, 5, 1),
            state: .active,
            isRewatch: true
        ))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.totalRewatches, 2)
        XCTAssertEqual(review.titlesRewatched, 1)
        XCTAssertEqual(review.rewatchedTitles.first?.title, "Rewatched Show")
        XCTAssertEqual(review.rewatchedTitles.first?.rewatchCount, 2)
    }

    @MainActor
    func testHeatmapAggregationPerDay() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show5 = makeItem(id: "tv_5", title: "Show 5", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        let show6 = makeItem(id: "tv_6", title: "Show 6", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        context.insert(show5)
        context.insert(show6)
        context.insert(makeEpisode(showID: 5, watchedAt: date(2026, 3, 3), runtime: 45))
        context.insert(makeEpisode(showID: 5, watchedAt: date(2026, 3, 3), runtime: 45, episodeNumber: 2))
        context.insert(makeEpisode(showID: 6, watchedAt: date(2026, 3, 5), runtime: 60))

        let movie = makeItem(id: "movie_9", title: "March Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.cachedRuntime = 120
        movie.lastStateChangeDate = date(2026, 3, 3)
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        let day3 = review.activityByDay[Calendar.current.startOfDay(for: date(2026, 3, 3))]
        XCTAssertEqual(day3?.minutes, 210)
        XCTAssertEqual(day3?.episodes, 2)
        XCTAssertEqual(day3?.movies, 1)

        let day5 = review.activityByDay[Calendar.current.startOfDay(for: date(2026, 3, 5))]
        XCTAssertEqual(day5?.minutes, 60)
        XCTAssertEqual(day5?.episodes, 1)

        XCTAssertEqual(review.totalMinutes, 270)
        XCTAssertEqual(review.totalSeriesMinutes, 150)
        XCTAssertEqual(review.totalMovieMinutes, 120)
        XCTAssertEqual(review.totalEpisodes, 3)
        XCTAssertEqual(review.totalMovies, 1)
        XCTAssertEqual(review.totalDaysWatched, 2)
        XCTAssertEqual(review.busiestDay?.minutes, 210)

        let pattern5 = review.titleWatchPatterns["tv_5"]
        XCTAssertEqual(pattern5?.episodeCount, 2)
        XCTAssertEqual(pattern5?.distinctDays, 1)
        XCTAssertEqual(pattern5?.maxEpisodesInDay, 2)
        XCTAssertEqual(pattern5?.immediateCount, 2)
        XCTAssertEqual(pattern5?.withinWeekCount, 2)
        XCTAssertEqual(pattern5?.distinctWeeks, 1)
    }

    @MainActor
    func testSeasonTasteOverridesSeriesTasteAndDrivesLovedCandidates() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(
            id: "tv_777", title: "Season Taste Show", type: .tvShow,
            releaseDate: date(2026, 1, 1), state: "Active"
        )
        show.tasteValue = "Like"
        context.insert(show)

        let season1 = TVSeason(seasonNumber: 1, name: "Season 1", episodeCount: 1, showID: 777)
        let season2 = TVSeason(seasonNumber: 2, name: "Season 2", episodeCount: 1, showID: 777)
        season2.tasteOverrideRaw = "Love"
        context.insert(season1)
        context.insert(season2)

        let first = TVEpisode(
            episodeNumber: 1, seasonNumber: 1, name: "S1E1", overview: "",
            runtime: 30, isWatched: true, showID: 777
        )
        first.watchedDate = date(2026, 1, 5)
        first.airDateValue = date(2026, 1, 5)
        let second = TVEpisode(
            episodeNumber: 1, seasonNumber: 2, name: "S2E1", overview: "",
            runtime: 30, isWatched: true, showID: 777
        )
        second.watchedDate = date(2026, 2, 5)
        second.airDateValue = date(2026, 2, 5)
        context.insert(first)
        context.insert(second)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)
        let january = review.titlesByDay[Calendar.current.startOfDay(for: date(2026, 1, 5))]?.first { $0.mediaID == "tv_777" }
        let february = review.titlesByDay[Calendar.current.startOfDay(for: date(2026, 2, 5))]?.first { $0.mediaID == "tv_777" }

        XCTAssertEqual(january?.tasteValue, "Like")
        XCTAssertEqual(february?.tasteValue, "Love")
        XCTAssertEqual(review.allWatchedTitles().first { $0.mediaID == "tv_777" }?.tasteValue, "Love")
        XCTAssertTrue(review.lovedCandidates().contains { $0.mediaID == "tv_777" })

        let pattern = review.titleWatchPatterns["tv_777"]
        XCTAssertEqual(pattern?.episodeCount, 2)
        XCTAssertEqual(pattern?.immediateCount, 2)
        XCTAssertEqual(pattern?.withinWeekCount, 2)
        XCTAssertEqual(pattern?.distinctWeeks, 2)
    }

    @MainActor
    func testThreeDayLagCountsAsImmediate() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_888", title: "Three Day Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        show.tasteValue = "Love"
        context.insert(show)
        context.insert(makeEpisode(
            showID: 888,
            watchedAt: date(2026, 1, 10),
            runtime: 30,
            airDate: date(2026, 1, 7)
        ))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)
        let pattern = review.titleWatchPatterns["tv_888"]
        XCTAssertEqual(pattern?.immediateCount, 1)
        XCTAssertEqual(pattern?.withinWeekCount, 1)
        XCTAssertEqual(pattern?.distinctWeeks, 1)
    }

    @MainActor
    func testYearScopingExcludesOutsideWindow() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        context.insert(makeEpisode(showID: 7, watchedAt: date(2025, 12, 31), runtime: 45))

        let movie = makeItem(id: "movie_10", title: "Jan Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.lastStateChangeDate = date(2026, 1, 1)
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.totalEpisodes, 0)
        XCTAssertEqual(review.totalMovies, 1)
    }

    @MainActor
    func testSeasonZeroSpecialsExcluded() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_50", title: "Specials Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Completed")
        context.insert(show)

        let s1 = makeEpisode(showID: 50, watchedAt: date(2026, 1, 5), runtime: 45, episodeNumber: 1)
        s1.seasonNumber = 1
        let s2 = makeEpisode(showID: 50, watchedAt: date(2026, 1, 5), runtime: 45, episodeNumber: 2)
        s2.seasonNumber = 1
        let special = makeEpisode(showID: 50, watchedAt: date(2026, 1, 5), runtime: 60, episodeNumber: 1)
        special.seasonNumber = 0
        special.uniqueID = "50_0_1"
        context.insert(s1)
        context.insert(s2)
        context.insert(special)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.totalEpisodes, 2)
        XCTAssertEqual(review.totalMinutes, 90)
        let dayKey = Calendar.current.startOfDay(for: date(2026, 1, 5))
        let titles = review.titlesByDay[dayKey] ?? []
        XCTAssertEqual(titles.count, 1)
        XCTAssertEqual(titles.first?.episodeCount, 2)
    }

    @MainActor
    func testTitlesByDayIncludesMoviesAndShows() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_60", title: "Day Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Completed")
        context.insert(show)
        context.insert(makeEpisode(showID: 60, watchedAt: date(2026, 3, 10), runtime: 45, episodeNumber: 1))
        context.insert(makeEpisode(showID: 60, watchedAt: date(2026, 3, 10), runtime: 45, episodeNumber: 2))

        let movie = makeItem(id: "movie_61", title: "Day Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.lastStateChangeDate = date(2026, 3, 10)
        movie.cachedRuntime = 120
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        let dayKey = Calendar.current.startOfDay(for: date(2026, 3, 10))
        let titles = review.titlesByDay[dayKey] ?? []
        XCTAssertEqual(titles.count, 2)
        let showEntry = titles.first { $0.type == .tvShow }
        XCTAssertEqual(showEntry?.episodeCount, 2)
        let movieEntry = titles.first { $0.type == .movie }
        XCTAssertEqual(movieEntry?.episodeCount, 0)
    }

    @MainActor
    func testEventLedgerCountsRepeatedMovieWatches() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let movie = makeItem(id: "movie_event", title: "Repeated Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.cachedRuntime = 100
        movie.lastStateChangeDate = date(2025, 12, 31)
        context.insert(movie)
        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: movie.id,
            watchedAt: date(2026, 3, 1),
            runtimeMinutes: 100,
            deduplicationKey: "movie-event-1"
        ))
        context.insert(WatchEvent(
            cycleID: UUID(),
            mediaID: movie.id,
            watchedAt: date(2026, 4, 1),
            runtimeMinutes: 100,
            deduplicationKey: "movie-event-2"
        ))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.totalMovies, 2)
        XCTAssertEqual(review.totalMinutes, 200)
        XCTAssertEqual(review.allWatchedTitles().filter { $0.title == "Repeated Movie" }.count, 1)
    }

    @MainActor
    func testMonthStatsAndMonthTitles() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_70", title: "Month Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        show.tasteValue = TasteValue.love.rawValue
        context.insert(show)
        context.insert(makeEpisode(showID: 70, watchedAt: date(2026, 8, 10), runtime: 50, episodeNumber: 1))
        context.insert(makeEpisode(showID: 70, watchedAt: date(2026, 8, 11), runtime: 50, episodeNumber: 2))

        let movie = makeItem(id: "movie_71", title: "Month Movie", type: .movie, releaseDate: date(2026, 2, 1), state: "Completed")
        movie.tasteValue = TasteValue.like.rawValue
        movie.lastStateChangeDate = date(2026, 8, 15)
        movie.cachedRuntime = 100
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)
        let augStats = review.monthStats(for: date(2026, 8, 1))

        XCTAssertEqual(augStats.movies, 1)
        XCTAssertEqual(augStats.series, 1)
        XCTAssertEqual(augStats.minutes, 200)

        let augTitles = review.monthTitles(for: date(2026, 8, 1))
        XCTAssertEqual(augTitles.count, 2)
        XCTAssertEqual(augTitles.first?.title, "Month Show") // Loved comes before Liked
    }

    @MainActor
    func testShareCandidatesDeduplicateTitlesAndPreferRatedWatches() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_80", title: "Loved Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        show.tasteValue = TasteValue.love.rawValue
        context.insert(show)
        context.insert(makeEpisode(showID: 80, watchedAt: date(2026, 7, 1), runtime: 45, episodeNumber: 1))
        context.insert(makeEpisode(showID: 80, watchedAt: date(2026, 7, 2), runtime: 45, episodeNumber: 2))

        let movie = makeItem(id: "movie_81", title: "Unrated Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.lastStateChangeDate = date(2026, 7, 3)
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.allWatchedTitles().map(\.title), ["Loved Show", "Unrated Movie"])
        XCTAssertEqual(review.favoriteCandidates().map(\.title), ["Loved Show"])
    }

    @MainActor
    func testShareCandidatesOnlyIncludeTitlesReleasedInReviewYear() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let oldMovie = makeItem(id: "movie_90", title: "Old Movie", type: .movie, releaseDate: date(2025, 1, 1), state: "Completed")
        oldMovie.tasteValue = TasteValue.love.rawValue
        oldMovie.lastStateChangeDate = date(2026, 7, 1)
        context.insert(oldMovie)

        let newMovie = makeItem(id: "movie_91", title: "New Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        newMovie.tasteValue = TasteValue.like.rawValue
        newMovie.lastStateChangeDate = date(2026, 7, 2)
        context.insert(newMovie)

        let oldShow = makeItem(id: "tv_92", title: "Old Show", type: .tvShow, releaseDate: date(2020, 1, 1), state: "Active")
        oldShow.tasteValue = TasteValue.love.rawValue
        context.insert(oldShow)
        context.insert(makeEpisode(showID: 92, watchedAt: date(2026, 7, 3), runtime: 45, airDate: date(2025, 6, 1)))

        let newShow = makeItem(id: "tv_93", title: "New Show", type: .tvShow, releaseDate: date(2020, 1, 1), state: "Active")
        newShow.tasteValue = TasteValue.love.rawValue
        context.insert(newShow)
        context.insert(makeEpisode(showID: 93, watchedAt: date(2026, 7, 4), runtime: 45, airDate: date(2026, 6, 1)))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(Set(review.allWatchedTitles().map(\.title)), ["Old Movie", "New Movie", "Old Show", "New Show"])
        XCTAssertEqual(Set(review.favoriteCandidates().map(\.title)), ["New Movie", "New Show"])
    }

    @MainActor
    func testShareCandidatesFallBackToAllWatchedTitlesWithoutRatings() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let movie = makeItem(id: "movie_82", title: "Unrated Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        movie.lastStateChangeDate = date(2026, 8, 1)
        context.insert(movie)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.favoriteCandidates().map(\.title), ["Unrated Movie"])
    }

    @MainActor
    func testShareCandidatesRankEquallyLovedShowsByYearlyEngagement() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let lightlyWatched = makeItem(id: "tv_83", title: "Lightly Watched", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        lightlyWatched.tasteValue = TasteValue.love.rawValue
        context.insert(lightlyWatched)
        context.insert(makeEpisode(showID: 83, watchedAt: date(2026, 8, 1), runtime: 45, episodeNumber: 1))

        let heavilyWatched = makeItem(id: "tv_84", title: "Heavily Watched", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        heavilyWatched.tasteValue = TasteValue.love.rawValue
        context.insert(heavilyWatched)
        context.insert(makeEpisode(showID: 84, watchedAt: date(2026, 8, 2), runtime: 45, episodeNumber: 1))
        context.insert(makeEpisode(showID: 84, watchedAt: date(2026, 8, 3), runtime: 45, episodeNumber: 2))
        context.insert(makeEpisode(showID: 84, watchedAt: date(2026, 8, 4), runtime: 45, episodeNumber: 3))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.favoriteCandidates().map(\.title), ["Heavily Watched", "Lightly Watched"])
    }

    @MainActor
    func testMovieShapedEventOnTVShowDoesNotCountAsWatchTime() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let watchedAt = date(2026, 11, 8)
        let show = makeItem(id: "tv_200", title: "Bogus Event Show", type: .tvShow, releaseDate: nil, state: "Completed")
        show.lastStateChangeDate = watchedAt
        context.insert(show)

        // The cloud-sync bug wrote this: a movie-shaped event whose runtime is the
        // show's cumulative runtime (98 × 22 minutes), all on one day.
        let cycle = WatchCycle(mediaID: show.id, kind: .tvShow, startedAt: watchedAt, completedAt: watchedAt, state: .completed)
        context.insert(cycle)
        context.insert(WatchEvent(
            cycleID: cycle.id,
            mediaID: show.id,
            watchedAt: watchedAt,
            source: .imported,
            runtimeMinutes: 2183,
            deduplicationKey: "\(cycle.id.uuidString):movie:import"
        ))
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.totalMinutes, 0)
        XCTAssertEqual(review.activityByDay[Calendar.current.startOfDay(for: watchedAt)]?.minutes ?? 0, 0)
    }

    @MainActor
    func testCurrentSeasonCompletionCountsAiredEpisodesOnly() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_901", title: "Completion Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        show.tasteValue = TasteValue.love.rawValue
        context.insert(show)

        let watched = TVEpisode(
            episodeNumber: 1, seasonNumber: 1, name: "E1", overview: "",
            runtime: 30, isWatched: true, showID: 901
        )
        watched.airDateValue = date(2026, 1, 1)
        watched.watchedDate = date(2026, 1, 2)

        let airedUnwatched = TVEpisode(
            episodeNumber: 2, seasonNumber: 1, name: "E2", overview: "",
            runtime: 30, isWatched: false, showID: 901
        )
        airedUnwatched.airDateValue = date(2026, 1, 8)

        let unaired = TVEpisode(
            episodeNumber: 3, seasonNumber: 1, name: "E3", overview: "",
            runtime: 30, isWatched: false, showID: 901
        )
        unaired.airDateValue = date(2027, 2, 1)

        context.insert(watched)
        context.insert(airedUnwatched)
        context.insert(unaired)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)
        let pattern = review.titleWatchPatterns["tv_901"]

        XCTAssertEqual(pattern?.completion, 0.5)
        XCTAssertEqual(pattern?.airedEpisodeCount, 2)
        XCTAssertEqual(pattern?.watchedAiredEpisodeCount, 1)
    }

    @MainActor
    func testDuplicateEpisodeEventsCountOnceForPattern() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let show = makeItem(id: "tv_902", title: "Duplicate Event Show", type: .tvShow, releaseDate: date(2026, 1, 1), state: "Active")
        show.tasteValue = TasteValue.love.rawValue
        context.insert(show)

        let episode = TVEpisode(
            episodeNumber: 1, seasonNumber: 1, name: "E1", overview: "",
            runtime: 30, isWatched: true, showID: 902
        )
        episode.airDateValue = date(2026, 1, 1)
        episode.watchedDate = date(2026, 1, 2)
        context.insert(episode)

        let cycleID = UUID()
        for offset in [0, 60] {
            context.insert(WatchEvent(
                cycleID: cycleID,
                mediaID: show.id,
                episodeID: episode.uniqueID,
                watchedAt: date(2026, 1, 2).addingTimeInterval(TimeInterval(offset)),
                source: .imported,
                runtimeMinutes: 30,
                deduplicationKey: "duplicate-\(offset)"
            ))
        }
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)
        let pattern = review.titleWatchPatterns["tv_902"]

        XCTAssertEqual(pattern?.episodeCount, 1)
        XCTAssertEqual(pattern?.maxEpisodesInDay, 1)
        XCTAssertEqual(pattern?.immediateCount, 1)
    }

    @MainActor
    func testPosterWallCandidatesIncludeLovedTitlesOnly() async throws {
        let fixture = try makeContainer()
        let container = fixture.container
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = container.mainContext

        let loved = makeItem(id: "movie_85", title: "Loved Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        loved.tasteValue = TasteValue.love.rawValue
        loved.lastStateChangeDate = date(2026, 9, 1)
        context.insert(loved)

        let liked = makeItem(id: "movie_86", title: "Liked Movie", type: .movie, releaseDate: date(2026, 1, 1), state: "Completed")
        liked.tasteValue = TasteValue.like.rawValue
        liked.lastStateChangeDate = date(2026, 9, 2)
        context.insert(liked)
        try context.save()

        let review = await YearInReviewService(modelContainer: container).compute(year: 2026)

        XCTAssertEqual(review.lovedCandidates().map(\.title), ["Loved Movie"])
    }
}
