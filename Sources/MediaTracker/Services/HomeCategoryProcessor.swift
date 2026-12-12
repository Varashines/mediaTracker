import Foundation
import SwiftData

private struct HomeCandidate {
    let id: String
    let type: MediaType
    let stateValue: String
    let releaseDate: Date?
    let lastStateChangeDate: Date?
    let lastInteractionDate: Date?
    let cachedNextAiringDate: Date?
    let storedIsUpcoming: Bool
    let remainingEpisodesCount: Int?
    let storedProgress: Double?
    let storedSmartBadgeLabel: String?

    init(item: MediaItem) {
        id = item.id
        type = item.type ?? .movie
        stateValue = item.stateValue
        releaseDate = item.releaseDate
        lastStateChangeDate = item.lastStateChangeDate
        lastInteractionDate = item.lastInteractionDate
        cachedNextAiringDate = item.cachedNextAiringDate
        storedIsUpcoming = item.storedIsUpcoming
        remainingEpisodesCount = item.remainingEpisodesCount
        storedProgress = item.storedProgress
        storedSmartBadgeLabel = item.storedSmartBadgeLabel
    }
}

extension MediaFilterActor {
    func processHomeCategory(now: Date, totalCount: Int, libraryVersion: Int? = nil) async throws -> PaginatedResult {
        // Reuse the whole payload when nothing that shapes the rails changed.
        let homeCacheKey: HomeResultCacheKey? = libraryVersion.map { version in
            HomeResultCacheKey(
                libraryVersion: version,
                day: Calendar.current.startOfDay(for: now),
                tasteVersion: UserDefaults.standard.integer(forKey: UserDefaultsKeys.tasteVersion.rawValue)
            )
        }
        if let homeCacheKey, let cached = homeResultCache, cached.key == homeCacheKey {
            return cached.result
        }

        let newLabel = SmartBadge.new.rawValue
        let bingeLabel = SmartBadge.bingeDrop.rawValue
        let finaleLabel = SmartBadge.finale.rawValue
        let premiereLabel = SmartBadge.premiere.rawValue
        let dislikeLabel = TasteValue.dislike.rawValue
        let completedState = MediaState.completedRaw
        let droppedState = MediaState.droppedRaw
        let activeState = MediaState.activeRaw
        let rewatchingState = MediaState.rewatchingRaw

        // Keep each predicate small: a four-way badge OR plus soft-delete/state
        // clauses exceeds the Swift type-checker budget. Badge-specific queries
        // also apply the candidate limit per badge instead of letting deleted or
        // unrelated rows consume another badge's scan budget.
        let streamingLabels = [newLabel, bingeLabel, finaleLabel, premiereLabel]

        let wishlistState = MediaState.wishlistRaw
        let pStateCandidates = #Predicate<MediaItem> { item in
            item.isSoftDeleted == false &&
            item.tasteValue != dislikeLabel &&
            (item.stateValue == activeState ||
             item.stateValue == rewatchingState ||
             (item.stateValue == wishlistState && (item.storedProgress ?? 0) > 0))
        }

        let distantFuture = Date.distantFuture
        let pTransition = #Predicate<MediaItem> { item in
            item.isSoftDeleted == false &&
            item.storedIsUpcoming == true && (
                (item.cachedNextAiringDate ?? distantFuture < now) ||
                (item.releaseDate ?? distantFuture < now)
            )
        }

        var descStateCandidates = FetchDescriptor<MediaItem>(predicate: pStateCandidates)
        descStateCandidates.propertiesToFetch = MediaItem.homeCandidateProperties

        var descTransition = FetchDescriptor<MediaItem>(predicate: pTransition)
        descTransition.propertiesToFetch = MediaItem.homeCandidateProperties

        var candidatesByID: [String: HomeCandidate] = [:]
        func absorb(_ items: [MediaItem]) {
            for item in items where item.stateValue != completedState && item.stateValue != droppedState {
                candidatesByID[item.id] = HomeCandidate(item: item)
            }
        }

        for label in streamingLabels {
            let predicate = #Predicate<MediaItem> { item in
                item.isSoftDeleted == false &&
                item.storedSmartBadgeLabel == label &&
                item.tasteValue != dislikeLabel
            }
            var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
            descriptor.propertiesToFetch = MediaItem.homeCandidateProperties
            absorb(try fetchAllBatches(descriptor))
        }
        absorb(try fetchAllBatches(descStateCandidates))
        absorb(try fetchAllBatches(descTransition))

        let homeResults = Array(candidatesByID.values)
        let latestWatchDates = WatchActivityResolver.latestWatchDates(
            mediaIDs: Set(homeResults.map(\.id)),
            showIDs: Set(homeResults.compactMap { $0.type == .tvShow ? Int($0.id.split(separator: "_").last ?? "") : nil }),
            completedMovieDates: Dictionary(uniqueKeysWithValues: homeResults.compactMap { candidate -> (String, Date)? in
                guard candidate.type == .movie,
                      candidate.stateValue == MediaState.completedRaw,
                      let date = candidate.lastStateChangeDate else { return nil }
                return (candidate.id, date)
            }),
            context: modelContext
        )
        let activeItems = homeResults
            .compactMap { item -> (HomeCandidate, Int, Date)? in
                // A movie has no episode progress, so the resolver only knows about one from a
                // WatchEvent — and nothing records an event when a title is merely marked In
                // Progress. Android's port reads the movie's own `lastInteractionDate` here
                // (HomeEligibility.showState), which is the field a synced state change
                // carries, so mirror that. Kept at the call site rather than in the resolver:
                // WatchedThisWeek shares it and must go on requiring an actual watch.
                let latestWatchDate = latestWatchDates[item.id]
                    ?? (item.type == .movie ? item.lastInteractionDate : nil)
                guard isHomeEligible(item, now: now, latestWatchDate: latestWatchDate) else { return nil }
                return (item, homeSortPriority(item), latestWatchDate ?? .distantPast)
            }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                if a.2 != b.2 { return a.2 > b.2 }
                return a.0.id < b.0.id
            }
            .map(\.0)

        let continueWatchingCandidates = Array(activeItems.prefix(20))
        let homeContinueWatching = try fetchItemsPreservingOrder(
            continueWatchingCandidates.map(\.id)
        ).map { toMetadata($0) }

        let comingSoonItems = homeResults.filter { item in
            let airDate = item.cachedNextAiringDate ?? .distantPast
            return airDate > now && item.stateValue != MediaState.completedRaw
        }.sorted {
            if ($0.cachedNextAiringDate ?? .distantPast) != ($1.cachedNextAiringDate ?? .distantPast) {
                return ($0.cachedNextAiringDate ?? .distantPast) < ($1.cachedNextAiringDate ?? .distantPast)
            }
            return $0.id < $1.id
        }
        let comingSoonCandidates = Array(comingSoonItems.prefix(40))
        let comingSoonMetadata = try fetchItemsPreservingOrder(
            comingSoonCandidates.map(\.id)
        ).map { toMetadata($0) }

        let pickOfDay = (try? fetchPickOfTheDay(now: now, libraryVersion: libraryVersion)) ?? []

        var addedDesc = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.isSoftDeleted == false }
        )
        addedDesc.propertiesToFetch = MediaItem.thumbnailProperties
        addedDesc.sortBy = [
            SortDescriptor<MediaItem>(\.dateAdded, order: .reverse),
            SortDescriptor<MediaItem>(\.title, order: .forward),
        ]
        addedDesc.fetchLimit = 20
        let recentlyAdded = (try? modelContext.fetch(addedDesc).map { toMetadata($0) }) ?? []

        let result = PaginatedResult(
            displayed: [],
            featuredUpcoming: [],
            recentlyAdded: recentlyAdded,
            homeContinueWatching: homeContinueWatching,
            grouped: [("Coming Soon", comingSoonMetadata)],
            pickOfTheDay: pickOfDay,
            recommendations: [],
            totalCount: totalCount
        )
        if let homeCacheKey {
            homeResultCache = (homeCacheKey, result)
        }
        return result
    }

    func fetchRecommendations(forceRefresh: Bool = false) async -> [MediaThumbnailMetadata] {
#if DEBUG
        let startedAt = Date()
#endif
        let tasteActor = TasteActor(modelContainer: modelContext.container)
        let recs = await tasteActor.calculateRecommendations(forceRefresh: forceRefresh)
        // One batched fault by library ID instead of per-item model(for:)
        // roundtrips (string IN-list — the SQL-safe shape).
        let ids = recs.map(\.itemID)
        let items: [MediaItem]
        if ids.isEmpty {
            items = []
        } else {
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { ids.contains($0.id) })
            descriptor.propertiesToFetch = MediaItem.thumbnailPropertiesWithCast
            items = (try? modelContext.fetch(descriptor)) ?? []
        }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let result: [MediaThumbnailMetadata] = recs.compactMap { rec -> MediaThumbnailMetadata? in
            guard let item = byID[rec.itemID] else { return nil }
            return MediaThumbnailMetadata(item: item, recommendationReason: rec.reason)
        }
#if DEBUG
        AppLogger.debug(
            "For You load: \(result.count) picks in \(Int(Date().timeIntervalSince(startedAt) * 1_000))ms",
            logger: AppLogger.performance
        )
#endif
        return result
    }

    func fetchPickOfTheDay(now: Date = Date(), libraryVersion: Int? = nil) throws -> [MediaThumbnailMetadata] {
        let calendar = Calendar.current
        let dayOfYear = calendar.ordinality(of: .day, in: .year, for: now) ?? 0
        let tasteVersion = UserDefaults.standard.integer(forKey: UserDefaultsKeys.tasteVersion.rawValue)

        if let libraryVersion,
           let cached = pickOfTheDayCache,
           cached.dayOfYear == dayOfYear,
           cached.libraryVersion == libraryVersion,
           cached.tasteVersion == tasteVersion {
            return cached.picks
        }

        let loveLabel = TasteValue.love.rawValue
        let pLoved = #Predicate<MediaItem> { item in
            item.tasteValue == loveLabel && item.isSoftDeleted == false
        }

        var lovedDesc = FetchDescriptor<MediaItem>(predicate: pLoved)
        lovedDesc.propertiesToFetch = MediaItem.thumbnailProperties
        lovedDesc.fetchLimit = 60

        let lovedItems = try modelContext.fetch(lovedDesc)
        guard !lovedItems.isEmpty else { return [] }

        let isWeekend = calendar.component(.weekday, from: now) >= 6

        let moviePicks = lovedItems.filter { $0.typeValue == "Movie" }
        let filtered = isWeekend ? lovedItems : (!moviePicks.isEmpty ? moviePicks : lovedItems)

        guard !filtered.isEmpty else { return [] }

        let pickCount = min(3, filtered.count)
        var indices = Set<Int>()
        var picks: [MediaItem] = []

        var seed = dayOfYear
        while indices.count < pickCount {
            seed = (seed &* 1103515245 &+ 12345) & 0x7FFFFFFF
            let idx = seed % filtered.count
            if indices.insert(idx).inserted {
                picks.append(filtered[idx])
            }
        }

        let results = picks.map { item in
            MediaThumbnailMetadata(item: item, recommendationReason: "Pick of the Day")
        }
        if let libraryVersion {
            pickOfTheDayCache = (
                dayOfYear: dayOfYear,
                libraryVersion: libraryVersion,
                tasteVersion: tasteVersion,
                picks: results
            )
        }
        return results
    }

    private func isHomeEligible(_ item: HomeCandidate, now: Date, latestWatchDate: Date?) -> Bool {
        if item.stateValue == MediaState.completedRaw ||
           item.stateValue == MediaState.droppedRaw ||
           item.stateValue == MediaState.onHoldRaw { return false }

        if item.storedIsUpcoming {
            let airDate = item.cachedNextAiringDate ?? item.releaseDate ?? .distantFuture
            if airDate > now { return false }
            let daysSinceAir = now.timeIntervalSince(airDate) / .secondsInDay
            if daysSinceAir > 5 { return false }
        }

        let isCaughtUp = (item.remainingEpisodesCount ?? 0) == 0 && (item.storedProgress ?? 0) > 0
        let nextAirDate = item.cachedNextAiringDate ?? .distantPast
        if isCaughtUp && nextAirDate > now && item.type == .tvShow { return false }

        let badge = item.storedSmartBadgeLabel
        let isNewDrop = SmartBadge.radarBadges.contains(where: { $0.rawValue == badge })
        if isNewDrop {
            if item.stateValue == MediaState.wishlistRaw && (item.storedProgress ?? 0) == 0 {
                let releaseDate = (item.type == .tvShow && (item.releaseDate ?? .distantFuture) <= now)
                    ? (item.releaseDate ?? .distantPast)
                    : (item.cachedNextAiringDate ?? item.releaseDate ?? .distantPast)
                let daysSinceRelease = now.timeIntervalSince(releaseDate) / .secondsInDay
                if daysSinceRelease < 0 || daysSinceRelease > 5 { return false }
            }
            return true
        }

        let isActive = item.stateValue == MediaState.activeRaw ||
                       item.stateValue == MediaState.rewatchingRaw ||
                       (item.storedProgress ?? 0) > 0
        if isActive {
            if (item.stateValue == MediaState.activeRaw || item.stateValue == MediaState.rewatchingRaw) &&
               (item.storedProgress ?? 0) == 0 {
                guard let latestWatchDate,
                      latestWatchDate >= now.addingTimeInterval(-.days30) else { return false }
            }
            return true
        }
        return false
    }

    private func homeSortPriority(_ item: HomeCandidate) -> Int {
        let badge = item.storedSmartBadgeLabel
        let isRecent = SmartBadge.recentBadges.contains(where: { $0.rawValue == badge })

        if isRecent {
            if badge == SmartBadge.premiere.rawValue { return 110 }
            if badge == SmartBadge.new.rawValue { return 100 }
            if badge == SmartBadge.finale.rawValue { return 95 }
            if badge == SmartBadge.bingeDrop.rawValue { return 90 }
            return 85
        }

        let isActive = item.stateValue == MediaState.activeRaw ||
                       item.stateValue == MediaState.rewatchingRaw ||
                       (item.storedProgress ?? 0) > 0
        if isActive { return 80 }
        return 0
    }
}
