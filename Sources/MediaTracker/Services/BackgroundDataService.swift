import Foundation
import SwiftData
import UserNotifications
import AppKit

@ModelActor
actor BackgroundDataService {
    var isThermalThrottled: Bool {
        // Phase 1 Optimization: Thermal Awareness for fanless M1 Air
        if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
            return true
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return true
        }
        return false
    }

    /// Single explicit save for batch callers that deferred per-item saves.
    func saveContext() {
        modelContext.saveReportingFailure()
    }

    func createNewMediaItem(uniqueID: String, tmdbID: Int, type: MediaType, title: String, overview: String, posterURL: String?, releaseDateString: String?) async -> (id: PersistentIdentifier?, isExisting: Bool) {
        // 1. Background uniqueness check
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.id == uniqueID })
        if let existing = try? modelContext.fetch(descriptor).first {
            return (existing.persistentModelID, true)
        }

        // 2. Create the item
        let releaseDate = releaseDateString != nil ? DateUtils.parseDate(releaseDateString) : nil
        let item = MediaItem(
            id: uniqueID, title: title, overview: overview,
            posterURL: posterURL, releaseDate: releaseDate, type: type)
        item.dateAdded = Date()
        modelContext.insert(item)

        // 3. Fetch full details immediately (force: true to avoid cached nil-poster responses)
        if type == .movie {
            _ = await self.refreshMovie(id: uniqueID, tmdbID: tmdbID, force: true)
        } else if type == .tvShow {
            _ = await self.refreshTVShow(id: uniqueID, tmdbID: tmdbID, force: true)
        }
        
        item.syncCachedProperties(dirty: .all)
        modelContext.saveReportingFailure()
        return (item.persistentModelID, false)
    }

    /// Rebuilds a show's season air dates and next-episode snapshot from its
    /// already-persisted episode rows. This is the offline/failed-provider
    /// fallback: it never invents a date and never touches watch history.
    @discardableResult
    func healShowDatesFromEpisodes(id: String) async -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        guard let item = try? modelContext.fetch(descriptor).first,
              item.modelContext != nil,
              !item.isDeleted,
              let tv = item.tvShowDetails else { return false }

        let now = Date()
        var changed = false

        for season in tv.seasons.liveModels where season.seasonNumber > 0 {
            if let day = season.earliestEpisodeAirDateString, season.airDate != day {
                season.airDate = day
                changed = true
            }
        }

        if tv.applyNextEpisodeFromCatalog(now: now, clearOnlyIfPast: true) {
            changed = true
        }

        if let premiere = tv.seriesPremiereEpisodeDate,
           ShowDateReconciliation.shouldReplacePremiere(existing: item.releaseDate, episodeDerived: premiere) {
            item.releaseDate = premiere
            changed = true
        }

        if changed {
            tv.recalculateCachedProperties(triggerSync: true, force: true)
            if modelContext.hasChanges {
                modelContext.saveReportingFailure()
            }
        }
        return changed
    }

    /// Repairs a bounded batch of titles that have no usable network poster.
    /// Runs on launch/wake so missing artwork does not require a manual refresh.
    ///
    /// A title whose artwork does not exist on TMDB keeps `posterURL == nil`, so
    /// the selection is intersected with a backoff: without it the same titles
    /// were forced-refreshed at every launch and wake, and retried five times
    /// each when the Mac woke offline.
    func repairMissingArtwork(limit: Int = 20, backoff: ArtworkRepairBackoff = ArtworkRepairBackoff()) async -> Int {
        guard !isThermalThrottled, APIClient.shared.isTMDBConfigured else { return 0 }
        let isOnline = await MainActor.run { NetworkMonitor.shared.isConnected }
        guard isOnline else { return 0 }

        let predicate = #Predicate<MediaItem> {
            !$0.isSoftDeleted && $0.posterURL == nil && $0.customPosterURL == nil
        }
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.title)]
        )
        // Fetch a window wider than the batch so recently attempted titles at the
        // front of the sort order cannot starve the ones behind them.
        descriptor.fetchLimit = max(1, limit) * 4
        guard let items = try? modelContext.fetch(descriptor), !items.isEmpty else { return 0 }

        let attempted = Array(items.filter { backoff.shouldAttempt($0.id) }.prefix(max(1, limit)))
        guard !attempted.isEmpty else { return 0 }
        backoff.recordAttempt(for: attempted.map(\.id))

        var repaired = 0
        for item in attempted {
            guard item.modelContext != nil,
                  let tmdbID = Int(item.id.split(separator: "_").last ?? "") else { continue }
            let success: Bool
            if item.type == .movie {
                success = await refreshMovie(id: item.id, tmdbID: tmdbID, force: true)
            } else if item.type == .tvShow {
                success = await refreshTVShow(id: item.id, tmdbID: tmdbID, metadataOnly: true, force: true)
            } else {
                success = false
            }
            if success, let poster = item.posterURL, !poster.isEmpty {
                repaired += 1
            }
        }

        if modelContext.hasChanges {
            modelContext.saveReportingFailure()
        }
        if repaired > 0 {
            Task { @MainActor in MediaStateService.shared.postBulkRefreshed() }
        }
        return repaired
    }

    func deleteMediaItem(id: String) async {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        guard let item = try? modelContext.fetch(descriptor).first else { return }
        
        let posterURL = item.posterURL
        let backdropURL = item.backdropURL
        let typePrefix = item.type == .movie ? "movie" : "tv"
        let tmdbID = item.id.split(separator: "_").last ?? ""
        
        // Clean up completedItemIDs in all collections before delete
        let allCollectionsDescriptor = FetchDescriptor<MediaCollection>()
        if let allCollections = try? modelContext.fetch(allCollectionsDescriptor) {
            for collection in allCollections {
                collection.completedItemIDs.removeAll { $0 == id }
            }
        }
        
        let cycles = (try? modelContext.fetch(
            FetchDescriptor<WatchCycle>(predicate: #Predicate { $0.mediaID == id })
        )) ?? []
        let events = (try? modelContext.fetch(
            FetchDescriptor<WatchEvent>(predicate: #Predicate { $0.mediaID == id })
        )) ?? []
        for event in events { modelContext.delete(event) }
        for cycle in cycles { modelContext.delete(cycle) }
        modelContext.delete(item)
        
        do {
            try modelContext.save()
            AppLogger.info("🗑️ Cascade Deletion: Deleted \(id) and all associated records.", logger: AppLogger.background)
        } catch {
            Task { @MainActor in AppErrorState.shared.surfaceError("Failed to delete item: \(error.localizedDescription)") }
        }
        
        await ImageCache.shared.removeImage(forKey: posterURL)
        await ImageCache.shared.removeImage(forKey: backdropURL)
        
        // Purge API detail cache so re-adding fetches fresh data
        if !tmdbID.isEmpty {
            APIClient.shared.removeCachedResponse(forKey: "\(typePrefix)_details_\(tmdbID).json")
            APIClient.shared.removeCachedResponse(forKey: "\(typePrefix)_details_v2_\(tmdbID).json")
        }
    }

    func clearDatabase() async {
        do {
            try modelContext.delete(model: WatchEvent.self)
            try modelContext.delete(model: WatchCycle.self)
            try modelContext.delete(model: MediaItem.self)
            try modelContext.delete(model: NetworkEntity.self)
            try modelContext.delete(model: GenreEntity.self)
            try modelContext.delete(model: LanguageEntity.self)
            try modelContext.delete(model: MediaCollection.self)
            try modelContext.delete(model: BadgeEntity.self)
            try modelContext.delete(model: PersonImageEntity.self)
            try modelContext.delete(model: StudioAliasEntity.self)
            try modelContext.delete(model: SearchCacheEntity.self)
            try modelContext.delete(model: ProviderEntity.self)
            try modelContext.save()
            
            // Clear caches as well
            await ImageCache.shared.clearFullCache()
            await APIClient.shared.clearDiskCache()
            URLCache.shared.removeAllCachedResponses()
            
            AppLogger.info("✅ Database cleared successfully.", logger: AppLogger.background)
        } catch {
            Task { @MainActor in AppErrorState.shared.surfaceError("Failed to clear database: \(error.localizedDescription)") }
        }
    }

    var lastHealedDate: Date?


    func refreshMetadata(for itemIDs: [String], metadataOnly: Bool = false, force: Bool = false) async {
        if isThermalThrottled {
            AppLogger.warning("🌡️ Thermal state serious or Low Power Mode active. Skipping background refresh.", logger: AppLogger.background)
            return
        }

        var errorCount = 0
        var refreshedIDs: [String] = []

        // Phase 2 Optimization: Controlled concurrent network calls.
        // The @ModelActor serializes model context writes, but the async network
        // calls inside refreshSingleItem release the actor, allowing other tasks
        // to make progress. This gives us parallel network I/O with safe serial writes.
        let maxConcurrent = 8
        await withTaskGroup(of: (Int, Bool).self) { group in
            var submitted = 0

            for (index, id) in itemIDs.prefix(maxConcurrent).enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (index, false) }
                    let ok = await self.refreshSingleItem(id: id, metadataOnly: metadataOnly, force: force, shouldSave: false)
                    return (index, ok)
                }
                submitted += 1
            }

            for await (index, success) in group {
                if success {
                    refreshedIDs.append(itemIDs[index])
                } else {
                    errorCount += 1
                }

                // Check thermal state mid-batch to prevent overheating during large refreshes
                if isThermalThrottled {
                    AppLogger.warning("🌡️ Thermal throttle detected mid-batch. Aborting remaining refreshes.", logger: AppLogger.background)
                    group.cancelAll()
                    break
                }

                if submitted < itemIDs.count {
                    let nextIndex = submitted
                    group.addTask { [weak self] in
                        guard let self else { return (nextIndex, false) }
                        let ok = await self.refreshSingleItem(id: itemIDs[nextIndex], metadataOnly: metadataOnly, force: force, shouldSave: false)
                        return (nextIndex, ok)
                    }
                    submitted += 1
                }
            }
        }

        // Flush buffered badge changes before the batch save
        await BadgeEngine.flushBadgeChanges(container: modelContext.container)

        // Phase 2 Optimization: Batch Save with Robust Error Handling
        do {
            if modelContext.hasChanges {
                try modelContext.save()
            }
        } catch {
            Task { @MainActor in AppErrorState.shared.surfaceError("Background refresh save failed: \(error.localizedDescription)") }
        }
        
        // Phase 5: Bulk Notification
        if !refreshedIDs.isEmpty {
            Task { @MainActor in
                MediaStateService.shared.postBulkRefreshed()
            }
        }
        
        AppLogger.info("✅ Background Refresh: Completed with \(errorCount) errors.", logger: AppLogger.background)
    }

    func refreshSingleItem(id: String, metadataOnly: Bool = false, force: Bool = false, shouldSave: Bool = true) async -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        guard let item = try? modelContext.fetch(descriptor).first else { return false }
        
        let tmdbIDString = item.id.split(separator: "_").last ?? item.id[...]
        guard let tmdbID = Int(tmdbIDString) else { return false }

        do {
            let itemType = item.type
            // Deduplication handled by APIClient in-flight coalescing (inFlightMovieDetails/TVDetails)
            let success: Bool
            if itemType == .movie {
                success = await self.refreshMovie(id: id, tmdbID: tmdbID, force: force)
            } else if itemType == .tvShow {
                success = await self.refreshTVShow(id: id, tmdbID: tmdbID, metadataOnly: metadataOnly, force: force)
            } else {
                success = false
            }
            if !success { return false }
            
            // Phase 5: Notification Scheduling (skip in tests)
            if NSClassFromString("XCTest") == nil {
                if item.type == .movie {
                    await NotificationManager.shared.cancelNotification(id: item.id, type: .movie)

                    await NotificationManager.shared.scheduleMovieNotification(
                        id: item.id, 
                        title: item.title, 
                        releaseDate: item.releaseDate, 
                        posterURL: item.effectivePosterURL
                    )
                } else if item.type == .tvShow, let tv = item.tvShowDetails {
                    await NotificationManager.shared.cancelNotification(id: item.id, type: .tvShow)

                    await NotificationManager.shared.scheduleTVNotification(
                        id: item.id, 
                        title: item.title, 
                        posterURL: item.effectivePosterURL, 
                        nextDate: tv.nextEpisodeDate, 
                        nextEpisodeNumber: tv.nextEpisodeNumber, 
                        nextSeasonNumber: tv.nextSeasonNumber, 
                        nextEpisodeTime: tv.nextEpisodeTime
                    )
                }
            }

            if shouldSave {
                try modelContext.save()
                let refreshedID = item.id
                let refreshedPID = item.persistentModelID
                Task { @MainActor in
                    MediaStateService.shared.postItemRefreshed(id: refreshedID, persistentID: refreshedPID)
                }
            }
            return true
        } catch {
            let title = item.title
            Task { @MainActor in AppErrorState.shared.surfaceError("Failed to refresh \(title): \(error.localizedDescription)") }
            return false
        }
    }

    func markAllEpisodesAsWatched(itemID: String) async {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == itemID })
        guard let item = try? modelContext.fetch(descriptor).first else { return }
        // Only mark what has aired; the fetch below also returns announced future episodes.
        let now = Date()
        
        let tmdbIDString = item.id.split(separator: "_").last ?? item.id[...]
        guard let tmdbID = Int(tmdbIDString) else { return }

        // 1. Force refresh TMDB details first to get the latest list of seasons and episodes
        _ = await refreshTVShow(id: itemID, tmdbID: tmdbID, metadataOnly: false, force: true)
        
        // Refetch the item to ensure context alignment
        guard let refreshedItem = try? modelContext.fetch(descriptor).first,
              let tv = refreshedItem.tvShowDetails else { return }
              
        // 2. Fetch and pre-populate missing episodes for seasons if needed
        let sDescriptor = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.showID == tmdbID })
        if let seasons = try? modelContext.fetch(sDescriptor) {
            let liveSeasons = seasons.liveModels
            // Specials (season 0) stay out of the auto-complete sweep. Both the
            // prefetch below and the marking loop read this, so one filter keeps
            // season 0 unmarked instead of being created-and-watched on refresh.
            let completionSeasons = liveSeasons.filter { $0.seasonNumber > 0 }
            
            // N+1 Prevention: Prefetch all episodes for this show into a map
            let eDescriptor = FetchDescriptor<TVEpisode>(predicate: #Predicate { $0.showID == tmdbID })
            let allEpisodes = (try? modelContext.fetch(eDescriptor)) ?? []
            var episodeMap = Dictionary(uniqueKeysWithValues: allEpisodes.compactMap { ep -> (String, TVEpisode)? in
                guard let uid = ep.uniqueID else { return nil }
                return (uid, ep)
            })
            
            // Fetch TVMaze once so each season can fill missing TMDB runtimes and
            // add valid episode rows that TMDB has not returned yet.
            let mazeId = tv.tvMazeID
            let mazeAll: [TVMazeEpisode] = (mazeId != nil && mazeId! > 0) ? (try? await APIClient.shared.fetchTVMazeEpisodes(tvMazeID: mazeId!, force: false)) ?? [] : []
            let mazeRawBySeason = TVMazeEpisode.rawBySeason(mazeAll)

            // Concurrent Fetching: Pre-fetch all missing season details in parallel to avoid sequential network bottleneck
            var results: [Int: [TVEpisodeResult]] = [:]
            await withTaskGroup(of: (Int, Result<[TVEpisodeResult], Error>).self) { group in
                for season in completionSeasons {
                    let sNum = season.seasonNumber
                    if season.episodes.isEmpty || season.episodes.count < season.episodeCount {
                        group.addTask {
                            do {
                                let eps = try await APIClient.shared.fetchSeasonDetails(tmdbID: tmdbID, seasonNumber: sNum)
                                return (sNum, .success(eps))
                            } catch {
                                return (sNum, .failure(error))
                            }
                        }
                    }
                }
                
                for await (sNum, res) in group {
                    switch res {
                    case .success(let eps):
                        results[sNum] = eps
                    case .failure(let error):
                        AppLogger.warning("⚠️ Failed to download details for season \(sNum) during auto-completion: \(error)", logger: AppLogger.background)
                    }
                }
            }
            
            for season in completionSeasons {
                if isThermalThrottled {
                    AppLogger.warning("🌡️ Thermal throttle during episode marking. Stopping early.", logger: AppLogger.background)
                    break
                }
                if season.tvShowDetails?.persistentModelID != tv.persistentModelID {
                    season.tvShowDetails = tv
                }
                
                let sNum = season.seasonNumber
                // If season has no episodes, or is missing some, fetch and populate
                if season.episodes.isEmpty || season.episodes.count < season.episodeCount {
                    if let tmdbEpisodes = results[sNum] {
                        let tvmazeRawForSeason = mazeRawBySeason[sNum] ?? []
                        let runtimeMap = RuntimeFallback.runtimeMap(
                            tmdbEpisodes: tmdbEpisodes,
                            tvmazeSeason: tvmazeRawForSeason
                        )
                        for ep in tmdbEpisodes {
                            let epUniqueID = "\(tmdbID)_\(sNum)_\(ep.episodeNumber)"
                            let epName = ep.name ?? "Episode \(ep.episodeNumber)"
                            let epOverview = ep.overview ?? ""
                            let runtime = runtimeMap[ep.episodeNumber] ?? ep.runtime
                            let episode: TVEpisode
                            if let existing = episodeMap[epUniqueID] {
                                episode = existing
                                episode.name = epName
                                episode.overview = epOverview
                                episode.airDate = ep.airDate
                                episode.runtime = runtime
                                episode.updateAirDateValue()
                            } else {
                                episode = TVEpisode(episodeNumber: ep.episodeNumber, seasonNumber: sNum, name: epName, overview: epOverview, airDate: ep.airDate, airstamp: nil, runtime: runtime, showID: tmdbID)
                                episode.showID = tmdbID
                                modelContext.insert(episode)
                                episodeMap[epUniqueID] = episode
                            }
                             
                            if episode.season?.persistentModelID != season.persistentModelID {
                                episode.season = season
                            }
                            if episode.isAvailable(asOf: now) { episode.markWatched(true) }
                        }
                        let existingNumbers = Set(tmdbEpisodes.map(\.episodeNumber))
                        let extras = RuntimeFallback.validExtras(
                            tmdbEpisodeNumbers: existingNumbers,
                            tvmazeSeason: tvmazeRawForSeason
                        )
                        if !extras.isEmpty {
                            for mazeEp in extras {
                                guard let n = mazeEp.number else { continue }
                                let uid = "\(tmdbID)_\(sNum)_\(n)"
                                if episodeMap[uid] != nil { continue }
                                let ep = TVEpisode(episodeNumber: n, seasonNumber: sNum, name: mazeEp.name ?? "Episode \(n)", overview: mazeEp.strippedSummary ?? "", airDate: mazeEp.airdate, airstamp: mazeEp.airstamp, runtime: mazeEp.runtime, showID: tmdbID)
                                ep.showID = tmdbID
                                ep.season = season
                                modelContext.insert(ep)
                                episodeMap[uid] = ep
                                if ep.isAvailable(asOf: now) { ep.markWatched(true) }
                            }
                            season.episodeCount = max(season.episodeCount, season.episodes.count)
                        }
                    }
                } else {
                    for episode in season.episodes where episode.isAvailable(asOf: now) {
                        episode.markWatched(true)
                    }
                }
            }
        }
        
        tv.recalculateCachedProperties(triggerSync: true, force: true)
        // A cache/metadata refresh is not a user interaction. Stamping lastInteractionDate
        // here made a refreshed title look freshly edited, so sync conflict resolution
        // (which keys on lastInteractionDate) discarded the other device's change.
        refreshedItem.lastUpdated = Date()
        refreshedItem.syncCachedProperties(dirty: .all)
        
        // Invalidate badge scan cache since episodes changed
        BadgeEngine.invalidateScan(for: refreshedItem.persistentModelID)
        
        do {
            await BadgeEngine.flushBadgeChanges(container: modelContext.container)
            try modelContext.save()
            AppLogger.info("✅ Deep Completion: Marked all episodes as watched for \(itemID).", logger: AppLogger.background)
            
            // Broadcast the refresh
            let refreshedPID = refreshedItem.persistentModelID
            await MainActor.run {
                MediaStateService.shared.postItemRefreshed(id: itemID, persistentID: refreshedPID)
            }
        } catch {
            Task { @MainActor in AppErrorState.shared.surfaceError("Failed to complete show: \(error.localizedDescription)") }
        }
    }

    // MARK: - TMDB Favorites Two-Way Sync

    /// Syncs favorites with TMDB:
    /// 1. Pushes local items marked as Love (.love) to TMDB favorites.
    /// 2. Pulls remote TMDB favorites into the local library: if already present, updates taste to Love; if missing, imports them as Love.
    func syncFavoritesWithTMDB() async -> (pushed: Int, pulled: Int) {
        guard APIClient.shared.isTMDBConfigured else { return (0, 0) }

        var pushedCount = 0
        var pulledCount = 0

        // Step 1: Push local Love items to TMDB
        let lovePredicate = #Predicate<MediaItem> { $0.tasteValue == "Love" && $0.isSoftDeleted == false }
        let loveDescriptor = FetchDescriptor<MediaItem>(predicate: lovePredicate)
        if let localLoved = try? modelContext.fetch(loveDescriptor) {
            for item in localLoved {
                let tmdbIDInt = Int(item.id.split(separator: "_").last ?? "") ?? Int(item.id) ?? 0
                guard tmdbIDInt > 0 else { continue }
                let mediaType = item.type ?? .movie
                if (try? await APIClient.shared.setTMDBFavorite(mediaType: mediaType, tmdbID: tmdbIDInt, favorite: true)) == true {
                    pushedCount += 1
                }
            }
        }

        // Step 2: Pull remote favorites (Movies and TV)
        let remoteMovies = (try? await APIClient.shared.fetchTMDBFavorites(mediaType: .movie)) ?? []
        let remoteTV = (try? await APIClient.shared.fetchTMDBFavorites(mediaType: .tvShow)) ?? []
        let remoteAll = remoteMovies + remoteTV

        // Resolve local membership once. This used to run one point query per
        // remote favourite — hundreds of sequential round-trips through the
        // actor's serialized context on a large account.
        let remoteIDs = remoteAll.map { remote -> String in
            "\(remote.type == .movie ? "movie" : "tv")_\(remote.id)"
        }
        var existingByID: [String: MediaItem] = [:]
        if !remoteIDs.isEmpty {
            var existingDescriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate { remoteIDs.contains($0.id) }
            )
            existingDescriptor.propertiesToFetch = MediaItem.thumbnailProperties
            let existing = (try? modelContext.fetch(existingDescriptor)) ?? []
            existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        for remote in remoteAll {
            let uniqueID = "\(remote.type == .movie ? "movie" : "tv")_\(remote.id)"
            if let existing = existingByID[uniqueID] {
                if existing.tasteValue != TasteValue.love.rawValue {
                    existing.tasteValue = TasteValue.love.rawValue
                    existing.lastInteractionDate = Date()
                    existing.syncCachedProperties(dirty: [])
                    pulledCount += 1
                }
            } else {
                guard let tmdbID = Int(remote.id) else { continue }
                let (pid, _) = await createNewMediaItem(
                    uniqueID: uniqueID,
                    tmdbID: tmdbID,
                    type: remote.type,
                    title: remote.title,
                    overview: remote.overview,
                    posterURL: remote.posterURL,
                    releaseDateString: remote.releaseDate
                )
                if let pid, let newItem = modelContext.model(for: pid) as? MediaItem {
                    newItem.tasteValue = TasteValue.love.rawValue
                    newItem.lastInteractionDate = Date()
                    newItem.syncCachedProperties(dirty: [])
                    existingByID[uniqueID] = newItem
                    pulledCount += 1
                }
            }
        }

        if pushedCount > 0 || pulledCount > 0 {
            modelContext.saveReportingFailure()
            await MainActor.run {
                MediaStateService.shared.postTasteChanged()
            }
        }

        return (pushedCount, pulledCount)
    }

}
