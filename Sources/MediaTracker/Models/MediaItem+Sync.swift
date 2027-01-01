import Foundation
import SwiftData

extension MediaItem {
    func syncCachedProperties(now: Date = Date(), dirty: CacheDirtyFlags = .all, userEditedWatchState: Bool = false) {
        let currentState = state ?? .wishlist
        let fullSync = dirty.contains(.all)

        // dirty [] means "only refresh cheap derived flags" (storedIsUpcoming).
        // Taste/mood-only mutations use this to avoid badge/cast/TV/searchable work.
        let wantsDerived = fullSync || !dirty.isEmpty

        if dirty.contains(.cast) || fullSync {
            syncCastCache(force: fullSync)
        }

        if (dirty.contains(.metadata) || dirty.contains(.progress) || fullSync) && wantsDerived {
            let skipNetwork = !fullSync && !dirty.contains(.metadata)
            // A progress-only change is already reflected in the denormalized
            // counters by `TVEpisode.applyWatchedState`. A full recount is only
            // needed when metadata (or a full sync) may have changed the catalog.
            let mayNeedRecount = fullSync || dirty.contains(.metadata)
            if type == .movie {
                syncMovieProperties(skipNetwork: skipNetwork)
            } else if type == .tvShow {
                syncTVProperties(
                    now: now,
                    currentState: currentState,
                    skipNetwork: skipNetwork,
                    forceRecalculate: mayNeedRecount,
                    userEditedWatchState: userEditedWatchState,
                    // The episode catalog only changes when metadata is refreshed.
                    // A progress-only sync (marking an episode) used to rebuild
                    // every episode ID for the show and re-query the item, on every
                    // spacebar press.
                    checkEpisodeCatalog: mayNeedRecount
                )
            }
            // Facet keys come from cached genres/providers/network, which only a
            // metadata refresh can change. This used to run a fetch + set diff on
            // every spacebar press.
            if mayNeedRecount, let context = modelContext {
                FacetIndexMaintenance.synchronize(item: self, in: context)
            }
        }

        if (dirty.contains(.badge) || fullSync) && wantsDerived {
            let oldLabel = storedSmartBadgeLabel
            let oldSparkle = storedSmartBadgeIsSparkle
            if let result = BadgeEngine.calculateBadge(for: self, now: now) {
                if result.label.rawValue != oldLabel || result.isSparkle != oldSparkle {
                    self.storedSmartBadgeLabel = result.label.rawValue
                    self.storedSmartBadgeIsSparkle = result.isSparkle
                }
            } else {
                if oldLabel != nil || oldSparkle != false {
                    self.storedSmartBadgeLabel = nil
                    self.storedSmartBadgeIsSparkle = false
                }
            }

            if oldLabel != storedSmartBadgeLabel {
                BadgeEngine.enqueueBadgeChange(old: oldLabel, new: storedSmartBadgeLabel)
                if let context = modelContext {
                    BadgeEngine.scheduleBadgeDeltaFlush(container: context.container)
                }
            }
        }

        if let airDate = cachedNextAiringDate ?? releaseDate {
            self.storedIsUpcoming = airDate > now
        } else {
            self.storedIsUpcoming = false
        }

        if (dirty.contains(.searchable) || fullSync) && wantsDerived {
            updateSearchableText()
        }
    }

    func syncCastCache(force: Bool = false) {
        guard let context = modelContext else { return }
        
        if !force, !storedCast.isEmpty { return }
        
        // Defensive: Use direct fetch instead of relationship to avoid "ghost objects" during background merges
        let currentID = self.id
        let descriptor = FetchDescriptor<CastMember>(predicate: #Predicate { $0.mediaID == currentID })
        
        do {
            let castMembers = try context.fetch(descriptor)
            if !castMembers.isEmpty {
                // Phase 5: Strict Deduplication by Name + Character
                var seen = Set<String>()
                var uniqueList: [SimpleCastMember] = []
                
                // Defensive: skip any objects that were deleted/detached during a concurrent merge
                let sortedRaw = castMembers
                    .liveModels
                    .filter { $0.characterName != "Creator" && $0.characterName != "Director" }
                    .sorted { $0.order < $1.order }
                
                for member in sortedRaw {
                    let key = "\(member.name)|\(member.characterName)"
                    if !seen.contains(key) {
                        seen.insert(key)
                        uniqueList.append(SimpleCastMember(
                            id: member.uniqueID ?? UUID().uuidString,
                            name: member.name,
                            characterName: member.characterName,
                            profileURL: member.profileURL,
                            order: member.order
                        ))
                    }
                    if uniqueList.count >= 30 { break }
                }
                
                self.storedCast = uniqueList
            }
        } catch {
            AppLogger.debug("🔍 syncCastCache: Fetch failed: \(error)", logger: AppLogger.sync)
        }
    }

    func syncMovieProperties(skipNetwork: Bool = false) {
        guard let movie = movieDetails else { return }
        self.cachedGenres = GenreMapper.standardize(movie.genres)
        self.cachedCreators = movie.creators
        self.cachedLanguage = movie.originalLanguage
        self.cachedNextAiringDate = self.releaseDate
        self.cachedRuntime = movie.runtime
        if !skipNetwork {
            self.cachedNetwork = Self.normalizeCommaSeparated(movie.network)
            self.cachedNetworkLogoPath = Self.normalizeCommaSeparated(movie.networkLogoPath)
        }
    }

    func syncTVProperties(now: Date, currentState: MediaState, skipNetwork: Bool = false, forceRecalculate: Bool = false, userEditedWatchState: Bool = false, checkEpisodeCatalog: Bool = true) {
        guard let tv = tvShowDetails else { return }
        
        // Reattach any orphaned seasons (same showID, but tvShowDetails == nil) so
        // the relationship count reflects all seasons. A season can be left detached
        // when it was created in a different ModelContext during a refresh/heal.
        // Only worth a query when the episode catalog may have changed: a watch
        // mark cannot detach a season.
        if checkEpisodeCatalog, let context = modelContext {
            let showID = tv.tmdbID
            let orphanDesc = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.showID == showID && $0.tvShowDetails == nil })
            if let orphans = try? context.fetch(orphanDesc), !orphans.isEmpty {
                for season in orphans {
                    season.tvShowDetails = tv
                }
            }
        }

        self.cachedGenres = GenreMapper.standardize(tv.genres)
        self.cachedCreators = tv.creators
        self.cachedLanguage = tv.originalLanguage
        self.cachedSeasonCount = tv.numberOfSeasons ?? tv.seasons.count
        if !skipNetwork {
            self.cachedNetwork = Self.normalizeCommaSeparated(tv.network)
            self.cachedNetworkLogoPath = Self.normalizeCommaSeparated(tv.networkLogoPath)
        }
        
        // Use Unified Logic - Only force recalculate if explicitly requested to heal drift
        let progressResult = tv.calculateProgress(now: now, forceRecalculate: forceRecalculate)
        self.cachedRuntime = progressResult.totalRuntime
        self.cachedWatchedEpisodeCount = progressResult.watchedCount
        self.remainingEpisodesCount = progressResult.remainingCount
        // Shows inherit their first-watch date from the earliest episode. Only
        // computed while unset, so this is a one-time scan per title.
        if firstWatchedAt == nil {
            recordFirstWatchIfNeeded(tv.earliestEpisodeFirstWatchDate)
        }
        if checkEpisodeCatalog {
            scheduleWatchHistoryCatalogCheck(tv: tv)
        }
        
        if progressResult.totalCount > 0 {
            self.cachedEpisodeRuntime = progressResult.averageEpisodeRuntime
            let progress = Double(progressResult.watchedCount) / Double(progressResult.totalCount)
            
            self.storedProgress = progress
            self.storedWatchProgressLabel = "\(progressResult.watchedCount)/\(progressResult.totalCount) EP"

            // Unified Auto-advance State Logic (runs before auto-mark so state is updated first)
            // Set stateValue directly to avoid re-triggering syncCachedProperties via the state setter
            // Re-watching is intentionally not excluded: finishing every episode of a
            // rewatch completes the title and closes the cycle, so the next
            // Re-watching selection starts a fresh one.
            //
            // `.completed` may only move on a *user edit* of an episode's watched
            // state, or when a new season/episode appears after the completion. A
            // background recount — import, episode backfill, cloud sync, heal — must
            // never demote a title the user marked completed. Two ordinary situations
            // used to do exactly that:
            //   • a show set to Completed before its episodes were fetched recounts
            //     as 0/N and was rewritten to Wishlist;
            //   • a Completed show that gains a season recounts as N/(N+1) and was
            //     rewritten to Active.
            // An unwatched episode dated after completion — aired or still upcoming —
            // is new content: the completion covered what existed then, so the show
            // returns to In Progress. A Completed show that is not all watched is
            // therefore never left Completed.
            let shouldReopenCompleted = currentState == .completed
                && !userEditedWatchState
                && progress < 1.0
                && tv.hasUnwatchedEpisodeAfterCompletion(after: lastStateChangeDate)
            let canLeaveCompleted = currentState != .completed || userEditedWatchState
            if shouldReopenCompleted {
                self.applyAutomaticState(.active, now: now)
            } else if progress >= 1.0 && currentState != .completed && currentState != .onHold && currentState != .dropped {
                self.applyAutomaticState(.completed, now: now)
            } else if progress > 0 && progress < 1.0 && (currentState == .wishlist || currentState == .completed) && canLeaveCompleted {
                self.applyAutomaticState(.active, now: now)
            } else if progress == 0 && (currentState == .active || currentState == .completed) && canLeaveCompleted {
                self.applyAutomaticState(.wishlist, now: now)
            }

            // Re-watching has no downward branch above, because a freshly started
            // rewatch also sits at 0%. Distinguish "started but nothing watched"
            // from "in progress" by the cycle: an empty rewatch that reaches 0%
            // was abandoned, so settle it and restore the pre-rewatch state.
            if progress <= 0, let context = modelContext {
                WatchHistoryCoordinator.abandonEmptyRewatchIfNeeded(item: self, context: context, now: now)
            }

            // Auto-mark: only if state is still Completed after auto-advance
            // This prevents re-marking when user unmarks an episode (progress drops → state changes to Active)
            if stateValue == "Completed" {
                let autoMark = PreferenceStore.shared.bool(AppPreference.autoMarkEpisodesWatched)
                if autoMark && tv.watchedEpisodesCount < tv.totalEpisodesCount {
                    let mediaID = self.id
                    var mutations: [(episodeID: String, watchedAt: Date, runtimeMinutes: Int?, isWatched: Bool)] = []
                    for season in tv.seasons.liveModels {
                        for ep in season.episodes.liveModels where !ep.isWatched && ep.isAvailable(asOf: now) {
                            // recordHistory: false, then one batched ledger write
                            // below. The default scheduled a fetch per episode, so
                            // completing a show queued hundreds of main-actor tasks.
                            ep.markWatched(true, recordHistory: false)
                            let epID = ep.uniqueID ?? "\(mediaID)_\(ep.seasonNumber)_\(ep.episodeNumber)"
                            mutations.append((episodeID: epID, watchedAt: now, runtimeMinutes: ep.runtime, isWatched: true))
                        }
                    }
                    if !mutations.isEmpty {
                        nonisolated(unsafe) let ctx = modelContext
                        let storeContainer = ctx?.container
                        Task { @MainActor in
                            guard let storeContainer else { return }
                            defer { withExtendedLifetime(storeContainer) {} }
                            guard let ctx else { return }
                            WatchHistoryCoordinator.batchRecordEpisodeMutations(
                                mediaID: mediaID,
                                mutations: mutations,
                                context: ctx
                            )
                            SaveCoordinator.shared.requestSave(ctx)
                        }
                    }
                    // markWatched already increments season.watchedEpisodesCount, tv.watchedEpisodesCount,
                    // tv.remainingEpisodesCount (if aired) and item.cachedRuntime — no manual fixup needed
                    self.remainingEpisodesCount = tv.remainingEpisodesCount
                    self.cachedWatchedEpisodeCount = tv.watchedEpisodesCount

                    if progressResult.totalCount > 0 {
                        let newProgress = Double(tv.watchedEpisodesCount) / Double(progressResult.totalCount)
                        self.storedProgress = newProgress
                        self.storedWatchProgressLabel = "\(tv.watchedEpisodesCount)/\(progressResult.totalCount) EP"
                        self.cachedEpisodeRuntime = progressResult.averageEpisodeRuntime
                    }

                    // All episodes now watched — no firstUnwatched
                    self.storedNextEpisodeLabel = nil
                    self.storedNextEpisodeRuntime = nil
                    self.cachedNextAiringDate = tv.nextEpisodeDate
                } else {
                    // No auto-mark needed, use original progressResult
                    if let next = progressResult.firstUnwatched {
                        self.storedNextEpisodeLabel = "S\(next.seasonNumber) E\(next.episodeNumber)"
                        self.storedNextEpisodeRuntime = next.runtime
                        self.cachedNextAiringDate = next.airDateAsDate ?? tv.nextEpisodeDate
                    } else {
                        self.storedNextEpisodeLabel = nil
                        self.storedNextEpisodeRuntime = nil
                        self.cachedNextAiringDate = tv.nextEpisodeDate
                    }
                }
            } else {
                // State is not Completed, no auto-mark, use original progressResult
                if let next = progressResult.firstUnwatched {
                    self.storedNextEpisodeLabel = "S\(next.seasonNumber) E\(next.episodeNumber)"
                    self.storedNextEpisodeRuntime = next.runtime
                    self.cachedNextAiringDate = next.airDateAsDate ?? tv.nextEpisodeDate
                } else {
                    self.storedNextEpisodeLabel = nil
                    self.storedNextEpisodeRuntime = nil
                    self.cachedNextAiringDate = tv.nextEpisodeDate
                }
            }
        } else {
            self.storedProgress = 0
            self.storedWatchProgressLabel = nil
            self.storedNextEpisodeLabel = nil
            self.storedNextEpisodeRuntime = nil
            self.cachedNextAiringDate = tv.nextEpisodeDate
        }
    }

    private func scheduleWatchHistoryCatalogCheck(tv: TVShowDetails) {
        let episodeIDs = tv.seasons.liveModels.flatMap { season in
            season.episodes.liveModels.map {
                $0.uniqueID ?? "\(id)_\(season.seasonNumber)_\($0.episodeNumber)"
            }
        }
        let mediaID = id

        Task { @MainActor in
            guard let container = DataService.modelContainer else { return }
            let context = container.mainContext
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == mediaID })
            descriptor.fetchLimit = 1
            guard let item = (try? context.fetch(descriptor))?.first,
                  item.modelContext != nil,
                  !item.isDeleted else { return }
            WatchHistoryCoordinator.reconcileEpisodeCatalog(
                item: item,
                mediaID: mediaID,
                knownIDs: episodeIDs,
                context: context
            )
            SaveCoordinator.shared.requestSave(context)
        }
    }

    func updateSearchableText() {
        let truncatedOverview = String(overview.prefix(200))
        var text = "\(title) \(truncatedOverview)"
        
        // Phase 4 Optimization: Use cached properties to avoid relationship faulting
        if !cachedGenres.isEmpty {
            text += " \(cachedGenres.joined(separator: " "))"
        }
        
        if !cachedCreators.isEmpty {
            text += " \(cachedCreators.joined(separator: " "))"
        }
        
        if !storedCast.isEmpty {
            text += " \(storedCast.map { $0.name }.joined(separator: " "))"
        }
        
        if let network = cachedNetwork {
            text += " \(network)"
        }

        if !cachedWatchProviders.isEmpty {
            text += " \(cachedWatchProviders.joined(separator: " "))"
        }
        
        if let lang = cachedLanguage {
            text += " \(lang) \(LanguageUtils.languageName(for: lang).lowercased())"
        }
        
        self.searchableText = text.lowercased()
    }

    static func normalizeCommaSeparated(_ value: String?) -> String? {
        guard let value else { return nil }
        let components = value.splitCommaTrimmed()
        guard !components.isEmpty else { return nil }
        return components.joined(separator: ", ")
    }
}

extension String {
    func splitCommaTrimmed() -> [String] {
        self.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
