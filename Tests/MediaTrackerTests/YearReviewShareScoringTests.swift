import XCTest
import SwiftData
@testable import MediaTracker

final class YearReviewShareScoringTests: XCTestCase {
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testFilmScoreRewardsPromptnessAndCapsRepeat() {
        let release = date(2026, 1, 1)

        // Same-day release watch with one watch day: 0.90 * 1.00 + 0.10 * 0.5.
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: release, firstWatched: release, watchDays: 1),
            0.95,
            accuracy: 0.0001
        )

        // A second watch day adds the remaining repeat credit.
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: release, firstWatched: release, watchDays: 2),
            1.00,
            accuracy: 0.0001
        )

        // Five days later: 0.90 * 0.85 + 0.10 * 0.5.
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: release, firstWatched: date(2026, 1, 6), watchDays: 1),
            0.815,
            accuracy: 0.0001
        )

        // Sixty days later: 0.90 * 0.25 + 0.10 * 0.5.
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: release, firstWatched: date(2026, 3, 2), watchDays: 1),
            0.275,
            accuracy: 0.0001
        )
    }

    func testFilmScoreWithoutReleaseOrWatchDateIsZero() {
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: nil, firstWatched: date(2026, 1, 1), watchDays: 1),
            0
        )
        XCTAssertEqual(
            YearReviewShareScoring.filmScore(releaseDate: date(2026, 1, 1), firstWatched: nil, watchDays: 1),
            0
        )
    }

    func testPercentileIsOneForSingletonAndSpansZeroToOne() {
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 0, count: 1), 1)
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 0, count: 2), 1)
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 1, count: 2), 0)
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 0, count: 3), 1)
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 1, count: 3), 0.5)
        XCTAssertEqual(YearReviewShareScoring.percentile(index: 2, count: 3), 0)
    }

    @MainActor
    func testMergedKeepsLoveTierAboveLikeTier() throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let series = makeTitles(
            [("Liked Series", .tvShow, "Like")],
            container: fixture.container
        )
        let films = makeTitles(
            [("Loved Film", .movie, "Love")],
            container: fixture.container
        )

        let merged = YearReviewShareScoring.merged(series: series, films: films)

        XCTAssertEqual(merged.map(\.title), ["Loved Film", "Liked Series"])
    }

    @MainActor
    func testBalancedSelectionKeepsSixSeriesAndFourFilmsWhenTopTenIsAllTV() throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let specs: [(String, MediaType, String)] =
            (1...10).map { ("Series \($0)", .tvShow, "Love") } +
            (1...10).map { ("Film \($0)", .movie, "Love") }
        let candidates = makeTitles(specs, container: fixture.container)

        let selected = YearReviewShareScoring.balancedSelection(from: candidates, limit: 10)

        XCTAssertEqual(selected.count, 10)
        XCTAssertEqual(selected.filter { $0.type == .tvShow }.count, 6)
        XCTAssertEqual(selected.filter { $0.type == .movie }.count, 4)
        // The selected list preserves merged order.
        let expected = (1...6).map { "Series \($0)" } + (1...4).map { "Film \($0)" }
        XCTAssertEqual(selected.map(\.title), expected)
    }

    @MainActor
    func testBalancedSelectionKeepsSixFilmsAndFourSeriesWhenTopTenIsAllFilms() throws {
        let fixture = try makeContainer()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let specs: [(String, MediaType, String)] =
            (1...10).map { ("Film \($0)", .movie, "Love") } +
            (1...10).map { ("Series \($0)", .tvShow, "Love") }
        let candidates = makeTitles(specs, container: fixture.container)

        let selected = YearReviewShareScoring.balancedSelection(from: candidates, limit: 10)

        XCTAssertEqual(selected.count, 10)
        XCTAssertEqual(selected.filter { $0.type == .tvShow }.count, 4)
        XCTAssertEqual(selected.filter { $0.type == .movie }.count, 6)
    }

    // MARK: - Fixtures

    private func makeContainer() throws -> (container: ModelContainer, directory: URL) {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self,
            MediaCollection.self, StudioAliasEntity.self,
            WatchCycle.self, WatchEvent.self
        ])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaTracker-ShareScoring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = ModelConfiguration(url: directory.appendingPathComponent("scoring.sqlite"))
        do {
            return (try ModelContainer(for: schema, configurations: [config]), directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    @MainActor
    private func makeTitles(
        _ specs: [(String, MediaType, String)],
        container: ModelContainer
    ) -> [YearWatchedTitle] {
        let context = container.mainContext
        var titles: [YearWatchedTitle] = []
        for (index, spec) in specs.enumerated() {
            let prefix = spec.1 == .movie ? "movie" : "tv"
            let item = MediaItem(
                id: "\(prefix)_\(index)_\(UUID().uuidString.prefix(6))",
                title: spec.0,
                overview: "",
                type: spec.1
            )
            item.tasteValue = spec.2
            context.insert(item)
            titles.append(YearWatchedTitle(
                id: item.persistentModelID,
                mediaID: item.id,
                title: spec.0,
                posterURL: nil,
                type: spec.1,
                tasteValue: spec.2,
                episodeCount: 0
            ))
        }
        try? context.save()
        return titles
    }
}
