import Foundation
import SwiftUI

/// Shared user actions for watch state and episode tracking. Views own feedback,
/// toasts, navigation, and animation; this service owns the mutation sequence.
@MainActor
struct TrackingCommands {
    enum NextEpisodeResult {
        case marked(TVEpisode)
        case loading
        case allWatched
        case unavailable
    }

    static func markNextEpisode(
        item: MediaItem,
        loadEpisodes: ((TVSeason) -> Void)? = nil
    ) -> NextEpisodeResult {
        guard item.modelContext != nil, let tv = item.tvShowDetails else { return .unavailable }

        if let next = tv.nextUnwatchedEpisode() {
            next.markWatched(true)
            item.commitChange(dirty: [.progress, .badge])
            return .marked(next)
        }

        let knownSeasons = tv.seasons.liveModels.filter {
            $0.seasonNumber > 0 && $0.episodeCount > 0
        }
        let incompleteSeason = knownSeasons
            .filter { season in
                let loaded = season.episodes.liveModels.count
                return loaded < max(season.episodeCount, season.totalEpisodesCount)
            }
            .sorted { $0.seasonNumber < $1.seasonNumber }
            .first

        if let incompleteSeason {
            guard let loadEpisodes else { return .unavailable }
            loadEpisodes(incompleteSeason)
            return .loading
        }

        // No seasons with a declared length means we know nothing about the show,
        // not that the user has finished it.
        return knownSeasons.isEmpty ? .unavailable : .allWatched
    }

    static func toggleWatched(item: MediaItem) {
        guard item.modelContext != nil else { return }
        item.state = item.state == .completed ? .wishlist : .completed
        item.commitChange(dirty: [.progress])
    }

    @discardableResult
    static func cycleStatus(item: MediaItem) -> MediaState? {
        guard item.modelContext != nil else { return nil }
        let allStates = MediaItem.availableStates(for: item.type ?? .movie, progress: item.storedProgress)
        guard !allStates.isEmpty else { return nil }

        let currentIndex = allStates.firstIndex(of: item.state ?? .wishlist) ?? 0
        let nextState = allStates[(currentIndex + 1) % allStates.count]
        item.state = nextState
        item.lastUpdated = Date()
        item.lastInteractionDate = Date()
        return nextState
    }

    static func toggleEpisode(
        _ episode: TVEpisode,
        onChanged: @escaping @MainActor () -> Void
    ) {
        guard episode.modelContext != nil else { return }
        episode.markWatched(!episode.isWatched)

        Task { @MainActor in
            onChanged()
            episode.season?.tvShowDetails?.recalculateCachedProperties(
                triggerSync: true,
                userEditedWatchState: true
            )
            if let context = episode.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = episode.season?.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
        }
    }

    static func updateWatchDate(_ date: Date, for episode: TVEpisode) {
        guard episode.modelContext != nil else { return }
        episode.watchedDate = date
        episode.lastWatchedDate = date
        let mediaID = episode.season?.tvShowDetails?.item?.id
        let episodeID = episode.uniqueID ?? "\(mediaID ?? "tv")_\(episode.seasonNumber)_\(episode.episodeNumber)"
        if let context = episode.modelContext, let mediaID {
            WatchHistoryCoordinator.updateEpisodeWatchDate(
                mediaID: mediaID,
                episodeID: episodeID,
                watchedAt: date,
                runtimeMinutes: episode.runtime,
                context: context
            )
        }
        Task { @MainActor in
            if let context = episode.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = episode.season?.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
        }
    }
}
