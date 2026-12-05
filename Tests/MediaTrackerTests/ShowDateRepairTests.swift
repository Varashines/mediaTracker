import XCTest
import SwiftData
@testable import MediaTracker

final class ShowDateReconciliationTests: XCTestCase {
    private let calendar = Calendar(identifier: .gregorian)

    private func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: Date()))!
    }

    func testCurrentUsesCalendarDays() {
        XCTAssertTrue(ShowDateReconciliation.isCurrent(day(0), now: Date(), calendar: calendar))
        XCTAssertTrue(ShowDateReconciliation.isCurrent(day(1), now: Date(), calendar: calendar))
        XCTAssertFalse(ShowDateReconciliation.isCurrent(day(-1), now: Date(), calendar: calendar))
    }

    func testPastTVMazeDateDoesNotBeatFutureTMDBDate() {
        let tmdb = AiringEpisode(date: day(3), season: 1, number: 2)
        let tvmaze = AiringEpisode(date: day(-30), season: 1, number: 1)

        let resolved = ShowDateReconciliation.resolveNextEpisode(
            tmdb: tmdb, tvmaze: tvmaze, local: nil, preferTVMaze: false, now: Date(), calendar: calendar
        )
        XCTAssertEqual(resolved, tmdb)
    }

    func testThaiShowPrefersTVMazeWhenBothAreCurrent() {
        let tmdb = AiringEpisode(date: day(3), season: 1, number: 2)
        let tvmaze = AiringEpisode(date: day(1), season: 1, number: 2)

        let resolved = ShowDateReconciliation.resolveNextEpisode(
            tmdb: tmdb, tvmaze: tvmaze, local: nil, preferTVMaze: true, now: Date(), calendar: calendar
        )
        XCTAssertEqual(resolved, tvmaze)
    }

    func testSeasonZeroSpecialIsIgnored() {
        let special = AiringEpisode(date: day(1), season: 0, number: 1)
        let resolved = ShowDateReconciliation.resolveNextEpisode(
            tmdb: special, tvmaze: nil, local: nil, preferTVMaze: false, now: Date(), calendar: calendar
        )
        XCTAssertNil(resolved)
    }

    func testNoCurrentCandidateReturnsNil() {
        let past = AiringEpisode(date: day(-2), season: 1, number: 1)
        let resolved = ShowDateReconciliation.resolveNextEpisode(
            tmdb: past, tvmaze: past, local: past, preferTVMaze: false, now: Date(), calendar: calendar
        )
        XCTAssertNil(resolved)
    }

    func testEarliestDayStringSkipsEmptyValues() {
        let result = ShowDateReconciliation.earliestDayString(["2026-12-09", nil, "", "2026-12-02"])
        XCTAssertEqual(result, "2026-12-02")
    }

    func testPremiereReplacementTolerance() {
        XCTAssertTrue(ShowDateReconciliation.shouldReplacePremiere(existing: nil, episodeDerived: day(0), calendar: calendar))
        XCTAssertFalse(ShowDateReconciliation.shouldReplacePremiere(existing: day(-2), episodeDerived: day(0), calendar: calendar))
        XCTAssertTrue(ShowDateReconciliation.shouldReplacePremiere(existing: day(-35), episodeDerived: day(0), calendar: calendar))
    }
}

final class ShowDateRepairTests: MTTestCase {
    private func makeContainer() throws -> (container: ModelContainer, directory: URL) {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self,
            MediaCollection.self, StudioAliasEntity.self,
            WatchCycle.self, WatchEvent.self
        ])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaTracker-ShowDates-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = ModelConfiguration(url: directory.appendingPathComponent("dates.sqlite"))
        return (try ModelContainer(for: schema, configurations: [config]), directory)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: Date()))!
    }

    private func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    @MainActor
    private func makeShow(
        in context: ModelContext,
        tmdbID: Int = 275947,
        state: String = "Wishlist",
        status: String = "In Production",
        nextEpisodeDate: Date?,
        releaseDate: Date?,
        lastUpdated: Date?
    ) -> (MediaItem, TVShowDetails) {
        let item = MediaItem(id: "tv_\(tmdbID)", title: "Buy My Boss", overview: "", type: .tvShow)
        item.stateValue = state
        item.releaseDate = releaseDate
        item.lastUpdated = lastUpdated
        item.storedIsUpcoming = false
        context.insert(item)

        let show = TVShowDetails(tmdbID: tmdbID)
        show.status = status
        show.nextEpisodeDate = nextEpisodeDate
        show.item = item
        item.tvShowDetails = show
        context.insert(show)
        return (item, show)
    }

    @MainActor
    func testLocalHealerRewritesStaleShowDatesFromEpisodes() async throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = fixture.container.mainContext

        let (item, show) = makeShow(
            in: context,
            nextEpisodeDate: day(-40),
            releaseDate: day(-40),
            lastUpdated: day(-80)
        )
        show.nextSeasonNumber = 1
        show.nextEpisodeNumber = 1

        let season = TVSeason(
            seasonNumber: 1,
            name: "Season 1",
            episodeCount: 2,
            airDate: dayString(day(-40)),
            showID: 275947
        )
        season.tvShowDetails = show
        show.seasons = [season]
        context.insert(season)

        let first = TVEpisode(
            episodeNumber: 1, seasonNumber: 1,
            name: "Episode 1", overview: "",
            airDate: dayString(day(-1)), runtime: 60, showID: 275947
        )
        first.airDateValue = day(-1)
        first.season = season
        let second = TVEpisode(
            episodeNumber: 2, seasonNumber: 1,
            name: "Episode 2", overview: "",
            airDate: dayString(day(3)), runtime: 60, showID: 275947
        )
        second.airDateValue = day(3)
        second.season = season
        season.episodes = [first, second]
        context.insert(first)
        context.insert(second)
        try context.save()

        let service = BackgroundDataService(modelContainer: fixture.container)
        let changed = await service.healShowDatesFromEpisodes(id: item.id)
        XCTAssertTrue(changed)

        let verifyContext = ModelContext(fixture.container)
        let refreshedItem = try verifyContext.fetch(FetchDescriptor<MediaItem>()).first!
        let refreshedShow = refreshedItem.tvShowDetails!
        let refreshedSeason = refreshedShow.seasons.first!

        XCTAssertTrue(calendar.isDate(refreshedItem.releaseDate!, inSameDayAs: day(-1)))
        XCTAssertTrue(calendar.isDate(refreshedShow.nextEpisodeDate!, inSameDayAs: day(3)))
        XCTAssertEqual(refreshedShow.nextSeasonNumber, 1)
        XCTAssertEqual(refreshedShow.nextEpisodeNumber, 2)
        XCTAssertEqual(refreshedSeason.airDate, dayString(day(-1)))
        XCTAssertFalse(first.isWatched)
        XCTAssertFalse(second.isWatched)
    }

    @MainActor
    func testRepairSelectorIncludesStaleWishlistAndExcludesEnded() throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = fixture.container.mainContext

        let (staleItem, _) = makeShow(
            in: context,
            tmdbID: 275947,
            state: "Wishlist",
            status: "In Production",
            nextEpisodeDate: day(-1),
            releaseDate: day(-40),
            lastUpdated: day(-30)
        )

        let (_, endedShow) = makeShow(
            in: context,
            tmdbID: 111,
            state: "Active",
            status: "Ended",
            nextEpisodeDate: day(-1),
            releaseDate: day(-400),
            lastUpdated: day(-30)
        )
        XCTAssertNotNil(endedShow)
        try context.save()

        let candidates = ShowDateRepairSelector.candidateIDs(in: context, now: Date(), cap: 10)
        XCTAssertEqual(candidates, [staleItem.id])
    }

    @MainActor
    func testRepairSelectorIgnoresFutureShowWithFreshUpdate() throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let context = fixture.container.mainContext

        _ = makeShow(
            in: context,
            tmdbID: 222,
            state: "Wishlist",
            status: "In Production",
            nextEpisodeDate: day(3),
            releaseDate: day(-40),
            lastUpdated: day(-1)
        )
        try context.save()

        XCTAssertTrue(ShowDateRepairSelector.candidateIDs(in: context, now: Date(), cap: 10).isEmpty)
    }

    @MainActor
    func testApplyNextEpisodeFromCatalogClearsOnlyPastState() {
        let show = TVShowDetails(tmdbID: 1)
        show.nextEpisodeDate = day(-3)
        show.nextSeasonNumber = 1
        show.nextEpisodeNumber = 1

        XCTAssertTrue(show.applyNextEpisodeFromCatalog(now: Date(), clearOnlyIfPast: true))
        XCTAssertNil(show.nextEpisodeDate)
        XCTAssertNil(show.nextSeasonNumber)
        XCTAssertNil(show.nextEpisodeNumber)

        show.nextEpisodeDate = day(3)
        show.nextSeasonNumber = 1
        show.nextEpisodeNumber = 1
        XCTAssertFalse(show.applyNextEpisodeFromCatalog(now: Date(), clearOnlyIfPast: true))
        XCTAssertNotNil(show.nextEpisodeDate)

        XCTAssertTrue(show.applyNextEpisodeFromCatalog(now: Date(), clearOnlyIfPast: false))
        XCTAssertNil(show.nextEpisodeDate)
    }
}
