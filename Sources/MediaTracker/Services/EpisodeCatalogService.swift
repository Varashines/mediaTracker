import Foundation
import SwiftData

/// Owns episode metadata fetch, source reconciliation, upsert, pruning, and
/// persistence policy. Screen view models only coordinate loading/error state.
@MainActor
struct EpisodeCatalogService {
    let item: MediaItem

    func fetchEpisodesIfNeeded(
        for seasonID: PersistentIdentifier,
        markAsWatched: Bool,
        force: Bool = false
    ) async {
        guard let tv = item.tvShowDetails,
              let season = tv.seasons.first(where: { $0.persistentModelID == seasonID }) else { return }

        // Always re-resolve TVMaze's authoritative count, but only run the
        // upsert/mark-watched pass on a full load so existing watches are safe.
        let needsFullLoad = force || !(season.episodeCount > 0 && season.episodes.count >= season.episodeCount)
        let tmdbID = tv.tmdbID
        let seasonNumber = season.seasonNumber
        let tvMazeID = tv.tvMazeID

        do {
            let isThai = (tv.originalLanguage ?? item.cachedLanguage) == "th"
            var episodes: [TVEpisodeResult] = []
            var canPruneStaleEpisodes = false
            var authoritativeCount = 0
            do {
                async let tmdbTask = APIClient.shared.fetchSeasonDetails(
                    tmdbID: tmdbID,
                    seasonNumber: seasonNumber,
                    force: force
                )
                async let tvmazeSeasonTask: [TVMazeEpisode] = {
                    guard let mazeID = tvMazeID, mazeID > 0 else { return [] }
                    return ((try? await APIClient.shared.fetchTVMazeEpisodes(
                        tvMazeID: mazeID,
                        force: force
                    )) ?? [])
                        .filter { $0.season == seasonNumber }
                        .sorted { ($0.number ?? 0) < ($1.number ?? 0) }
                }()
                let tmdbEpisodes = try? await tmdbTask
                let tvmazeSeason = await tvmazeSeasonTask
                let mazeSeasonEps: [TVEpisodeResult] = tvmazeSeason.compactMap { ep in
                    guard let n = ep.number else { return nil }
                    return TVEpisodeResult(
                        episodeNumber: n,
                        name: ep.name,
                        overview: ep.strippedSummary,
                        airDate: ep.airdate,
                        runtime: ep.runtime
                    )
                }

                if let tmdbEpisodes {
                    episodes = (isThai && !mazeSeasonEps.isEmpty)
                        ? mazeSeasonEps
                        : RuntimeFallback.reconcile(tmdbEpisodes: tmdbEpisodes, tvmazeSeason: tvmazeSeason)
                    canPruneStaleEpisodes = !tvmazeSeason.isEmpty
                } else {
                    guard !mazeSeasonEps.isEmpty else {
                        throw URLError(.badServerResponse)
                    }
                    episodes = (isThai && !mazeSeasonEps.isEmpty)
                        ? mazeSeasonEps
                        : RuntimeFallback.reconcile(tmdbEpisodes: [], tvmazeSeason: tvmazeSeason)
                }
                authoritativeCount = (isThai && !mazeSeasonEps.isEmpty) ? mazeSeasonEps.count : episodes.count
            } catch {
                episodes = try await APIClient.shared.fetchSeasonDetails(
                    tmdbID: tmdbID,
                    seasonNumber: seasonNumber,
                    force: force
                )
                authoritativeCount = episodes.count
            }

            await MainActor.run {
                guard item.modelContext != nil, !item.isDeleted else { return }
                guard let currentSeason = item.tvShowDetails?.seasons
                    .first(where: { !$0.isDeleted && $0.modelContext != nil && $0.persistentModelID == seasonID }) else { return }
                let now = Date()

                let batchDescriptor = FetchDescriptor<TVEpisode>(predicate: #Predicate { $0.showID == tmdbID })
                let existingEpisodes = (try? item.modelContext?.fetch(batchDescriptor)) ?? []
                var existingMap: [String: TVEpisode] = [:]
                for ep in existingEpisodes {
                    if let uid = ep.uniqueID { existingMap[uid] = ep }
                }

                for ep in episodes {
                    let epUniqueID = "\(tmdbID)_\(seasonNumber)_\(ep.episodeNumber)"
                    let episode = existingMap[epUniqueID] ?? TVEpisode(
                        episodeNumber: ep.episodeNumber,
                        seasonNumber: seasonNumber,
                        name: ep.name ?? "Episode \(ep.episodeNumber)",
                        overview: ep.overview ?? "",
                        airDate: ep.airDate,
                        airstamp: nil,
                        runtime: ep.runtime,
                        showID: tmdbID
                    )

                    if episode.modelContext == nil {
                        episode.season = currentSeason
                        item.modelContext?.insert(episode)
                    } else if episode.season?.persistentModelID != currentSeason.persistentModelID {
                        episode.season = currentSeason
                    }
                    episode.name = ep.name ?? "Episode \(ep.episodeNumber)"
                    episode.overview = ep.overview ?? ""
                    episode.airDate = ep.airDate
                    episode.runtime = ep.runtime
                    episode.updateAirDateValue()

                    if needsFullLoad { episode.markWatched(markAsWatched) }
                }

                currentSeason.episodeCount = authoritativeCount
                if let seasonAirDate = ShowDateReconciliation.earliestDayString(episodes.map(\.airDate)),
                   currentSeason.airDate != seasonAirDate {
                    currentSeason.airDate = seasonAirDate
                }
                if seasonNumber == 1,
                   let premiereString = episodes.first(where: { $0.episodeNumber == 1 })?.airDate,
                   let premiere = DateUtils.parseDate(premiereString),
                   ShowDateReconciliation.shouldReplacePremiere(existing: item.releaseDate, episodeDerived: premiere) {
                    item.releaseDate = premiere
                }
                item.tvShowDetails?.applyNextEpisodeFromCatalog(now: now)
                item.tvShowDetails?.recalculateCachedProperties(triggerSync: true, force: true)
                item.syncCachedProperties(dirty: [.progress, .badge])
                if (needsFullLoad || isThai) && canPruneStaleEpisodes {
                    let validIDs = Set(episodes.map { "\(tmdbID)_\(seasonNumber)_\($0.episodeNumber)" })
                    let prefix = "\(tmdbID)_\(seasonNumber)_"
                    for (uid, ep) in existingMap where uid.hasPrefix(prefix) && !validIDs.contains(uid) {
                        if ep.isWatched { continue }
                        if ep.modelContext != nil { item.modelContext?.delete(ep) }
                    }
                }
            }
        } catch {
            await MainActor.run {
                AppErrorState.shared.surfaceError("Failed to fetch episodes: \(error.localizedDescription)")
            }
        }
    }
}
