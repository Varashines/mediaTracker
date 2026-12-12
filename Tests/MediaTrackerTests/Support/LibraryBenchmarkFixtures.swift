import Foundation
import SwiftData
@testable import MediaTracker

@MainActor
enum LibraryBenchmarkFixtures {
    static func makeStore(
        titleCount: Int,
        directory: URL,
        includeEpisodes: Bool = true
    ) throws -> ModelContainer {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            WatchCycle.self, WatchEvent.self, NetworkEntity.self, GenreEntity.self,
            LanguageEntity.self, MediaFacetIndex.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(url: directory.appendingPathComponent("benchmark.store"))]
        )
        let context = container.mainContext
        let now = Date()

        for index in 0..<titleCount {
            let isTV = index % 10 < 3
            let id = String(format: "%@_%06d", isTV ? "tv" : "movie", index)
            let title = index % 10 == 0
                ? String(format: "Rare Needle %06d", index)
                : String(format: "Benchmark Title %06d", index)
            let item = MediaItem(id: id, title: title, overview: "Synthetic benchmark overview", type: isTV ? .tvShow : .movie)
            item.stateValue = [MediaState.wishlistRaw, MediaState.activeRaw, MediaState.completedRaw][index % 3]
            item.tasteValue = [TasteValue.none.rawValue, TasteValue.love.rawValue, TasteValue.like.rawValue][index % 3]
            item.dateAdded = now.addingTimeInterval(-Double(index) * 60)
            item.releaseDate = now.addingTimeInterval(-Double(index % 365) * .days1)
            item.lastInteractionDate = now.addingTimeInterval(-Double(index % 30) * .days1)
            item.cachedGenres = index % 2 == 0 ? ["Drama"] : ["Comedy"]
            item.cachedLanguage = index % 2 == 0 ? "en" : "th"
            item.cachedNetwork = index % 2 == 0 ? "Example Network" : "Other Network"
            item.cachedRuntime = 90 + index % 60
            item.isSoftDeleted = index % 97 == 0
            item.searchableText = "\(title.lowercased()) synthetic benchmark overview"

            if isTV, includeEpisodes {
                let details = TVShowDetails(tmdbID: index)
                let season = TVSeason(seasonNumber: 1, name: "Season 1", episodeCount: 2, showID: index)
                for number in 1...2 {
                    season.episodes.append(TVEpisode(
                        episodeNumber: number,
                        seasonNumber: 1,
                        name: "Episode \(number)",
                        overview: "",
                        isWatched: index % 4 == 0,
                        showID: index
                    ))
                }
                details.seasons.append(season)
                item.tvShowDetails = details
            }
            context.insert(item)
            context.insert(MediaFacetIndex(
                mediaItemID: id,
                kind: .network,
                key: (index % 2 == 0 ? "Example Network" : "Other Network").lowercased()
            ))
            context.insert(MediaFacetIndex(
                mediaItemID: id,
                kind: .genre,
                key: (index % 2 == 0 ? "Drama" : "Comedy").lowercased()
            ))
            if index % 500 == 499 { try context.save() }
        }
        try context.save()
        return container
    }
}
