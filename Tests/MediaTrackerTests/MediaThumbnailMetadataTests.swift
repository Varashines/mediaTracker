import XCTest
import SwiftData
@testable import MediaTracker

@MainActor
final class MediaThumbnailMetadataTests: MTTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            NetworkEntity.self, GenreEntity.self, LanguageEntity.self
        ])
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func makeItem(in container: ModelContainer) -> MediaItem {
        let item = MediaItem(id: "movie_1", title: "Original", overview: "", type: .movie)
        container.mainContext.insert(item)
        return item
    }

    func testUnchangedMetadataIsEqual() throws {
        let container = try makeContainer()
        let item = makeItem(in: container)

        XCTAssertEqual(
            MediaThumbnailMetadata(item: item),
            MediaThumbnailMetadata(item: item)
        )
    }

    func testEveryVisualFieldParticipatesInEquality() throws {
        let container = try makeContainer()
        let mutations: [(String, (MediaItem) -> Void)] = [
            ("title", { $0.title = "Changed" }),
            ("poster", { $0.posterURL = "https://example.test/poster.jpg" }),
            ("custom poster", { $0.customPosterURL = "https://example.test/custom.jpg" }),
            ("backdrop", { $0.backdropURL = "https://example.test/backdrop.jpg" }),
            ("logo", { $0.titleLogoURL = "https://example.test/logo.png" }),
            ("runtime", { $0.cachedRuntime = 142 }),
            ("release date", { $0.releaseDate = Date(timeIntervalSince1970: 2_000_000_000) }),
            ("type", { $0.typeValue = MediaType.tvShow.rawValue }),
            ("state", { $0.stateValue = MediaState.completedRaw }),
            ("theme", { $0.themeColorHex = "#123456" }),
            ("progress", { $0.storedProgress = 0.5 }),
            ("watch progress label", { $0.storedWatchProgressLabel = "5/10 EP" }),
            ("next episode label", { $0.storedNextEpisodeLabel = "S2 E3" }),
            ("upcoming", { $0.storedIsUpcoming = true }),
            ("badge", { $0.storedSmartBadgeLabel = SmartBadge.new.rawValue }),
            ("sparkle", { $0.storedSmartBadgeIsSparkle = true }),
            ("remaining episodes", { $0.remainingEpisodesCount = 4 }),
            ("next air date", { $0.cachedNextAiringDate = Date(timeIntervalSince1970: 2_000_000_000) }),
            ("genres", { $0.cachedGenres = ["Drama"] }),
            ("last interaction", { $0.lastInteractionDate = Date(timeIntervalSince1970: 2_000_000_000) }),
            ("taste", { $0.tasteValue = TasteValue.love.rawValue }),
            ("network", { $0.cachedNetwork = "Example Network" }),
            ("network logo", { $0.cachedNetworkLogoPath = "/example.png" }),
            ("provider", { $0.cachedWatchProviders = ["Example Provider"] }),
            ("provider logo", { $0.cachedWatchProviderLogoPaths = ["/provider.png"] })
        ]

        for (name, mutate) in mutations {
            let item = makeItem(in: container)
            let before = MediaThumbnailMetadata(item: item)
            mutate(item)
            let after = MediaThumbnailMetadata(item: item)

            XCTAssertNotEqual(before, after, "Changing \(name) must invalidate the card")
        }
    }

    func testRecommendationReasonParticipatesInEquality() throws {
        let container = try makeContainer()
        let item = makeItem(in: container)

        XCTAssertNotEqual(
            MediaThumbnailMetadata(item: item, recommendationReason: "Because you liked A"),
            MediaThumbnailMetadata(item: item, recommendationReason: "Because you liked B")
        )
    }

    func testCardViewEqualityIncludesBadgeFields() throws {
        let container = try makeContainer()
        let item = makeItem(in: container)
        let before = MediaThumbnailView(metadata: MediaThumbnailMetadata(item: item))

        item.storedSmartBadgeLabel = SmartBadge.new.rawValue
        item.storedSmartBadgeIsSparkle = true
        item.remainingEpisodesCount = 4
        let after = MediaThumbnailView(metadata: MediaThumbnailMetadata(item: item))

        XCTAssertNotEqual(before, after, "Badge changes must invalidate the cached card view")
    }
}
