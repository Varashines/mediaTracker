import XCTest
@testable import MediaTracker

final class SeasonRefreshScopeTests: XCTestCase {
    /// 2026-12-13 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_797_163_200)

    private func brief(_ number: Int, airDate: String? = nil, episodeCount: Int = 10) -> TMDBSeasonBrief {
        TMDBSeasonBrief(season_number: number, name: "Season \(number)", episode_count: episodeCount, air_date: airDate)
    }

    func testForceFetchesEverySeason() {
        let all = [brief(0), brief(1, airDate: "2020-01-01"), brief(2, airDate: "2021-01-01")]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [0, 1, 2], force: true, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [0, 1, 2])
    }

    func testFirstImportFetchesEverySeason() {
        let all = [brief(1), brief(2), brief(3, airDate: "2026-11-01")]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [1, 2, 3])
    }

    func testWeeklyRefreshFetchesOnlyTheNewestStoredSeason() {
        let all = [
            brief(0),
            brief(1, airDate: "2020-01-01"),
            brief(2, airDate: "2022-01-01"),
            brief(3, airDate: "2024-01-01"),
        ]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [0, 1, 2, 3], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [3])
    }

    func testRecentlyEndedSeasonIsStillSwept() {
        let all = [
            brief(1, airDate: "2020-01-01"),
            brief(2, airDate: "2026-11-20"),
            brief(3, airDate: "2026-12-05"),
        ]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [1, 2, 3], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [2, 3])
    }

    /// A season that premiered months ago can still have just ended; comparing the
    /// premiere date alone skipped its schedule corrections. 20 weekly episodes from
    /// 2026-08-01 put the estimated finale at 2026-12-12, inside the 45-day window.
    func testLongRunningSeasonWithRecentEstimatedFinaleIsStillSwept() {
        let all = [
            brief(1, airDate: "2025-01-01"),
            brief(2, airDate: "2026-08-01", episodeCount: 20),
            brief(3, airDate: "2026-12-10"),
        ]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [1, 2, 3], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [2, 3])
    }

    func testLongFinishedSeasonOutsideWindowIsNotSwept() {
        let all = [
            brief(1, airDate: "2025-01-01", episodeCount: 20),
            brief(2, airDate: "2026-12-10"),
        ]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [1, 2], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [2])
    }

    func testSeasonMissingFromTheLibraryIsBackfilled() {
        let all = [
            brief(0),
            brief(1, airDate: "2020-01-01"),
            brief(2, airDate: "2021-01-01"),
            brief(3, airDate: "2022-01-01"),
        ]
        // Season 2 was never persisted even though the show is up to date.
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [0, 1, 3], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [2, 3])
    }

    func testStoredSpecialsAreNotRefetchedRoutinely() {
        let all = [brief(0, airDate: "2019-01-01"), brief(1, airDate: "2026-12-01")]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [0, 1], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [1])
    }

    func testSeasonWithoutAirDateIsKeptOnlyWhenItIsNewestOrMissing() {
        let all = [brief(1), brief(2), brief(3, airDate: "2026-12-01")]
        let result = SeasonRefreshScope.seasonsToFetch(
            from: all, existingSeasonNumbers: [1, 2, 3], force: false, now: now
        )
        XCTAssertEqual(result.map(\.season_number), [3])
    }
}
