import os
import Foundation
import SwiftData
import SQLite3

#if os(macOS)
import AppKit
#endif

import Observation

@ModelActor
private actor DripSyncSelectionActor {
    func staleOrIncompleteItemIDs(before staleThreshold: Date, limit: Int) throws -> [String] {
        // Priority 0: titles still carrying the import placeholder.
        //
        // A title imported from the cloud starts life as "Importing...", because a cloud row carries
        // no name — the refresh writes the fetched one back, but only for titles it actually visits.
        // An imported title is brand new, so it is neither missing `lastUpdated` nor stale, and the
        // drip would never return to it: it would stay misnamed for the thirty days it takes to
        // become stale. These are picked up regardless of age, because a title called "Importing..."
        // is wrong however recently it arrived.
        //
        // The literal has to match `MediaItem.importPlaceholder`; a predicate cannot reference it.
        let placeholderPredicate = #Predicate<MediaItem> { item in
            !item.isSoftDeleted && item.title == "Importing..."
        }
        var placeholderDesc = FetchDescriptor<MediaItem>(predicate: placeholderPredicate)
        placeholderDesc.propertiesToFetch = [\.id]
        placeholderDesc.fetchLimit = limit
        let placeholders = try modelContext.fetch(placeholderDesc).map(\.id)
        if !placeholders.isEmpty { return placeholders }

        // Priority 1: Incomplete items missing lastUpdated (across all states)
        let incompletePredicate = #Predicate<MediaItem> { item in
            !item.isSoftDeleted && item.lastUpdated == nil
        }
        var incompleteDesc = FetchDescriptor<MediaItem>(predicate: incompletePredicate)
        incompleteDesc.propertiesToFetch = [\.id]
        incompleteDesc.fetchLimit = limit
        let incomplete = try modelContext.fetch(incompleteDesc).map(\.id)
        if !incomplete.isEmpty {
            return incomplete
        }

        let stalePredicate = #Predicate<MediaItem> { item in
            !item.isSoftDeleted &&
            (item.stateValue == "Active" || item.stateValue == "Rewatching" || item.stateValue == "Wishlist") &&
            (item.lastUpdated == nil || item.lastUpdated! < staleThreshold)
        }
        var staleDesc = FetchDescriptor<MediaItem>(predicate: stalePredicate)
        staleDesc.propertiesToFetch = [\.id, \.typeValue, \.lastUpdated]
        let staleItems = try modelContext.fetch(staleDesc)
        let statusByTMDBID = try providerStatusByTMDBID()
        return Array(staleItems.lazy
            .filter { item in
                guard let tmdbID = Self.tmdbID(from: item.id) else { return false }
                let type = MediaType(rawValue: item.typeValue) ?? .movie
                return MediaRefreshPolicy.shouldRefresh(
                    status: statusByTMDBID[tmdbID],
                    type: type,
                    lastUpdated: item.lastUpdated
                )
            }
            .prefix(limit)
            .map(\.id))
    }

    private func providerStatusByTMDBID() throws -> [Int: String] {
        var movieDesc = FetchDescriptor<MovieDetails>()
        movieDesc.propertiesToFetch = [\.tmdbID, \.status]
        var tvDesc = FetchDescriptor<TVShowDetails>()
        tvDesc.propertiesToFetch = [\.tmdbID, \.status]
        var result: [Int: String] = [:]
        for details in try modelContext.fetch(movieDesc) {
            if let status = details.status { result[details.tmdbID] = status }
        }
        for details in try modelContext.fetch(tvDesc) {
            if let status = details.status { result[details.tmdbID] = status }
        }
        return result
    }

    private nonisolated static func tmdbID(from id: String) -> Int? {
        Int(id.split(separator: "_").last ?? "")
    }
}

/// Selects shows whose show-level dates are stale enough to rewrite from the
/// providers. Kept separate from the fetch loop so the selection rules are
/// testable with an in-memory container.
enum ShowDateRepairSelector {
    static func candidateIDs(in context: ModelContext, now: Date = Date(), cap: Int) -> [String] {
        guard cap > 0 else { return [] }

        var itemDescriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { item in
                !item.isSoftDeleted && item.typeValue == "TV Show"
            }
        )
        itemDescriptor.propertiesToFetch = [
            \.id, \.stateValue, \.storedIsUpcoming, \.lastUpdated, \.releaseDate,
        ]
        guard let items = try? context.fetch(itemDescriptor) else { return [] }

        var showDescriptor = FetchDescriptor<TVShowDetails>()
        showDescriptor.propertiesToFetch = [\.tmdbID, \.status, \.nextEpisodeDate]
        let shows = (try? context.fetch(showDescriptor)) ?? []
        var showByTMDBID: [Int: TVShowDetails] = [:]
        for show in shows { showByTMDBID[show.tmdbID] = show }

        let today = Calendar.current.startOfDay(for: now)
        let recentCutoff = now.addingTimeInterval(-.days7)

        struct Candidate {
            let id: String
            let isUpcoming: Bool
            let isWishlist: Bool
            let isStale: Bool
        }
        var candidates: [Candidate] = []

        for item in items {
            guard item.stateValue != MediaState.completedRaw,
                  item.stateValue != MediaState.droppedRaw,
                  item.releaseDate != nil,
                  let tmdbID = Int(item.id.split(separator: "_").last ?? ""),
                  let show = showByTMDBID[tmdbID] else { continue }

            // Ended/Canceled shows have no further dates to discover.
            guard MediaRefreshPolicy.refreshInterval(for: show.status, type: .tvShow) != nil else { continue }

            let nextHasPassed = show.nextEpisodeDate.map {
                Calendar.current.startOfDay(for: $0) < today
            } ?? false
            let isWishlist = item.stateValue == MediaState.wishlistRaw
            let isStale = item.lastUpdated == nil || item.lastUpdated! < recentCutoff
            guard nextHasPassed || (isWishlist && isStale) else { continue }

            candidates.append(Candidate(
                id: item.id,
                isUpcoming: item.storedIsUpcoming,
                isWishlist: isWishlist,
                isStale: isStale
            ))
        }

        candidates.sort { lhs, rhs in
            if lhs.isUpcoming != rhs.isUpcoming { return lhs.isUpcoming }
            if lhs.isWishlist != rhs.isWishlist { return lhs.isWishlist }
            if lhs.isStale != rhs.isStale { return lhs.isStale }
            return lhs.id < rhs.id
        }
        return candidates.prefix(cap).map(\.id)
    }
}

/// Coordinates background synchronization and database healing tasks while the app is idle or closed.
@MainActor
@Observable
class BackgroundTaskManager {
    /// Signposter for background maintenance passes (category "background").
    static let backgroundSignposter = OSSignposter(subsystem: "com.mediaTracker", category: "background")
    static let shared = BackgroundTaskManager()
    
    var isImportActive: Bool = false
    var isRepairingMissingDates: Bool = false
    private var badgeRefreshInFlight = false
    private var premiereRefreshInFlight = false
    var lastDateRepairSummary: String? = nil
    var activeTaskDescription: String? = nil

    private var isScheduled = false
    private var container: ModelContainer?
    
    private var isDripSyncing = false

    private var periodicBadgeTask: Task<Void, Never>?

    private var isThermalThrottled: Bool {
        ProcessInfo.processInfo.thermalState == .serious
            || ProcessInfo.processInfo.thermalState == .critical
            || ProcessInfo.processInfo.isLowPowerModeEnabled
    }
     
    private init() {}
    
    func handleIdleStateChange(isIdle: Bool) {
        if isIdle && !isDripSyncing {
            isDripSyncing = true
            Task {
                await performDripSync()
            }
        } else if !isIdle {
            isDripSyncing = false
        }
    }

    private func performDripSync() async {
        guard let container = container, !isImportActive else { isDripSyncing = false; return }
        guard !isThermalThrottled else { isDripSyncing = false; return }
        guard NetworkMonitor.shared.isConnected else {
            AppLogger.info("💧 Drip Sync skipped — device is offline", logger: AppLogger.background)
            isDripSyncing = false
            return
        }
        defer { isDripSyncing = false }

        let now = Date()
        let staleThreshold = now.addingTimeInterval(-.days30)
        
        do {
            // Keep database selection off the UI actor. The subsequent service owns
            // its own background context for the heavier metadata work.
            let selector = DripSyncSelectionActor(modelContainer: container)
            let itemIDs = try await selector.staleOrIncompleteItemIDs(before: staleThreshold, limit: 5)
            if !itemIDs.isEmpty {
                AppLogger.info("💧 Drip Sync: Refreshing \(itemIDs.count) stale/incomplete items...", logger: AppLogger.background)
                
                // Use BackgroundDataService for the heavy lifting
                let backgroundService = BackgroundDataService(modelContainer: container)
                await backgroundService.refreshMetadata(for: itemIDs, metadataOnly: false, force: false)
                
                // Rebuild hub counts after drip sync populates cachedWatchProviders
                let sync = DiscoverySyncService(modelContainer: container)
                try? await BackgroundOperationGate.shared.performSync(container: container) {
                    await sync.syncLibrary(force: true)
                }
                
                // broadcast UI update
                await MainActor.run {
                    MediaStateService.shared.postMediaStateChanged()
                }
            }

            // Poster colours for titles that have none — a handful per drip, cheap, and no TMDB
            // call. Runs whether or not anything was stale, so a title added since the last pass
            // picks up its colour without being opened first.
            let colorService = BackgroundDataService(modelContainer: container)
            let colored = await colorService.backfillPosterColors(limit: 10)
            if colored > 0 {
                AppLogger.info("🎨 Backfilled \(colored) poster colours.", logger: AppLogger.background)
            }
        } catch {
            AppLogger.error("💧 Drip Sync failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    func start(container: ModelContainer) {
        self.container = container
        guard !isScheduled else { return }
        isScheduled = true
        
        if !PreferenceStore.shared.bool(AppPreference.skipStartupTasks) {
            Task.detached(priority: .background) {
                await self.refreshStaleBadges()
                await DatabaseMigrations.runAllIfNeeded(container: container)
                await self.repairStaleShowDatesIfNeeded(container: container)
                await self.refreshStalePremiereBadges()

                // Drain the poster-colour queue once, at launch.
                //
                // Bounded by what is actually missing, so after the first run this costs a single
                // empty fetch. It finishes the titles the one-off backfill never reached — the
                // queue is only ever the ones with no colour at all — and it is not a migration, so
                // it converges rather than running once and leaving a new gap behind it. Anything
                // added while the app is running is picked up by the drip instead.
                let colorService = BackgroundDataService(modelContainer: container)
                let colored = await colorService.backfillPosterColors(limit: 250)
                if colored > 0 {
                    AppLogger.info("🎨 Backfilled \(colored) poster colours at launch.", logger: AppLogger.background)
                }
            }
        }

        // Schedule automated JSON backup (daily)
        Task.detached(priority: .background) {
            await self.runAutomatedBackup()
        }

        // Periodic badge refresher (runs every 30 minutes while app is running)
        periodicBadgeTask?.cancel()
        periodicBadgeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
                guard !Task.isCancelled, let self else { break }
                if !SleepManager.shared.isAsleep && !self.isThermalThrottled {
                    await self.refreshStaleBadges()
                    await self.refreshStalePremiereBadges()
                    // Cheap while the five-hour/unchanged gates hold, and it
                    // guarantees a changed library is backed up even if the
                    // 6-hour background scheduler never fires.
                    await self.runAutomatedBackup()
                }
            }
        }
        
        #if os(macOS)
        let activity = NSBackgroundActivityScheduler(identifier: "com.mediatracker.backgroundSync")
        // Schedule to run periodically, e.g., every 6 hours
        activity.interval = 6 * 60 * 60
        activity.qualityOfService = .background
        activity.repeats = true
        
        activity.schedule { [weak self] (completion: @escaping NSBackgroundActivityScheduler.CompletionHandler) in
            Task {
                await self?.performBackgroundSync()
                completion(.finished)
            }
        }
        AppLogger.debug("🕒 Scheduled background activity: \(activity.identifier)", logger: AppLogger.background)
        #endif
    }

    /// Hard-deletes items that were soft-deleted more than `retentionSeconds` ago. Safe to call
    /// repeatedly — when nothing matches it returns immediately.
    func purgeSoftDeleted(retentionSeconds: TimeInterval = .secondsInDay) async {
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else { return }
        guard !isThermalThrottled else { return }

        let cutoff = Date().addingTimeInterval(-retentionSeconds)
        do {
            try await BackgroundOperationGate.shared.performExtract(label: "softDeletePurge", container: container) {
                let context = ModelContext(container)
                let predicate = #Predicate<MediaItem> { item in
                    item.isSoftDeleted == true
                }
                var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
                descriptor.propertiesToFetch = [\.id, \.title, \.softDeletedAt, \.cachedNetwork, \.cachedGenres, \.cachedLanguage, \.storedSmartBadgeLabel]
                let softDeleted = (try? context.fetch(descriptor)) ?? []
                let stale = softDeleted.filter { ($0.softDeletedAt ?? .distantFuture) < cutoff }
                guard !stale.isEmpty else { return }

                AppLogger.info("🗑️ Purging \(stale.count) soft-deleted items past undo window...", logger: AppLogger.background)

                let staleIDs = stale.map(\.id)
                FacetIndexMaintenance.removeEntries(forItemIDs: staleIDs, in: context)

                let syncItems: [(id: String, network: String?, genres: [String], language: String?, badge: String?, providers: [String])] = stale.map {
                    ($0.id, $0.cachedNetwork, $0.cachedGenres, $0.cachedLanguage, $0.storedSmartBadgeLabel, $0.cachedWatchProviders)
                }

                for item in stale {
                    await NotificationManager.shared.cancelNotification(id: item.id, type: item.type ?? .movie)
                    await ImageCache.shared.removeImage(forKey: item.posterURL)
                    await ImageCache.shared.removeImage(forKey: item.backdropURL)
                    let mediaID = item.id
                    let events = (try? context.fetch(
                        FetchDescriptor<WatchEvent>(predicate: #Predicate { $0.mediaID == mediaID })
                    )) ?? []
                    let cycles = (try? context.fetch(
                        FetchDescriptor<WatchCycle>(predicate: #Predicate { $0.mediaID == mediaID })
                    )) ?? []
                    // Void rather than delete: the void has to reach the cloud before the
                    // rows can go, or another device resurrects them. The next successful
                    // sync pushes these voids and then drains the orphaned rows.
                    for event in events where event.voidedAt == nil {
                        event.voidedAt = Date()
                    }
                    for cycle in cycles where cycle.state != .archived {
                        cycle.state = .archived
                    }
                    context.delete(item)
                }
                // Intentional background batch save — purge is off the UI frame
                // and must be durable before DiscoverySyncService runs.
                context.saveReportingFailure()

                let sync = DiscoverySyncService(modelContainer: container)
                for entry in syncItems {
                    await sync.updateItemDeleted(network: entry.network, genres: entry.genres, language: entry.language, badge: entry.badge, providers: entry.providers)
                }

                await MainActor.run {
                    MediaStateService.shared.postMediaStateChanged()
                }
            }
        } catch {
            AppLogger.error("🗑️ Soft-delete purge failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }
    
    private func performBackgroundSync() async {
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else {
            AppLogger.info("🔄 Background sync skipped — app is sleeping", logger: AppLogger.background)
            return
        }
        AppLogger.info("🔄 Background sync started...", logger: AppLogger.background)

        await refreshStaleBadges()
        await purgeSoftDeleted()

        let isOnline = NetworkMonitor.shared.isConnected
        if isOnline {
            // Opportunistic: backfill per-season aggregate cast for shows that
            // predate the feature (bounded to a few seasons per run).
            await refreshMissingSeasonCast()
            await backfillMissingLibraryMetadata()
            await refreshStalePremiereBadges()
            await repairMissingDates(force: false, cap: 15)
        } else {
            AppLogger.info("🔄 Background network sync skipped — device is offline", logger: AppLogger.background)
        }

        // Opportunistic: run migrations if needed.
        await DatabaseMigrations.runAllIfNeeded(container: container)

        // Secondary Background Tasks
        Task.detached(priority: .background) { [weak self] in
            await self?.performAutomatedBackup(force: false)

            if isOnline {
                // Serialize sync + heal through the gate to prevent overlapping operations
                try? await BackgroundOperationGate.shared.performBoth(label: "backgroundSync", container: container) {
                    let syncService = DiscoverySyncService(modelContainer: container)
                    await syncService.syncLibrary(force: false)
                } sync: {
                    let maintenance = BackgroundDataService(modelContainer: container)
                    try await maintenance.performLibraryHeal()
                }
            }
        }
    }

    
    /// Scans for items that have crossed a time threshold (e.g. from Upcoming to Recent)
    /// and triggers a badge recalculation so the UI is always accurate.
    /// Backfills per-season aggregate cast for shows that predate the feature.
    /// Bounded to a few seasons per run to avoid hammering the API.
    /// Scans via the denormalized `seasonCastCount` field so the whole seasons
    /// table is never materialized and no relationships are faulted during the scan.
    func refreshMissingSeasonCast(cap: Int = 15) async {
        let signpostState = Self.backgroundSignposter.beginInterval("healSeasonCast")
        defer { Self.backgroundSignposter.endInterval("healSeasonCast", signpostState) }
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else { return }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.seasonNumber > 0 && $0.episodeCount > 0 && $0.seasonCastCount == 0 })
        descriptor.fetchLimit = cap * 2
        let seasons = (try? context.fetch(descriptor)) ?? []
        guard !seasons.isEmpty else { return }

        let service = BackgroundDataService(modelContainer: container)
        var fetched = 0
        var backfilled = 0
        for season in seasons where fetched < cap {
            guard let showID = season.showID else { continue }
            if !season.seasonCast.isEmpty {
                // One-time counter backfill for seasons that predate the
                // denormalized field — no network call needed.
                season.seasonCastCount = season.seasonCast.liveModels.count
                backfilled += 1
                continue
            }
            await service.refreshSeasonCast(tmdbID: showID, seasonNumber: season.seasonNumber, save: false)
            fetched += 1
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if fetched > 0 {
            // One save for the whole batch instead of one per season.
            await service.saveContext()
        }
        if backfilled > 0 {
            // Intentional background batch save — season-cast counter backfill.
            context.saveReportingFailure()
        }
        AppLogger.info("🎬 Refreshed season cast for \(fetched) seasons (\(backfilled) counters backfilled)", logger: AppLogger.background)
    }

    /// Comprehensive post-import and background backfill:
    /// Refreshes all items missing genres, cast, or child details (TMDB/TVMaze) in concurrent batches.
    func backfillMissingLibraryMetadata(
        priorityIDs: [String] = [],
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async {
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep || SleepManager.shared.isSleepBlocked else { return }
        guard !isThermalThrottled else { return }

        let context = ModelContext(container)
        var targetIDs = Set(priorityIDs)
        var titleMap: [String: String] = [:]

        // Find all items in the library that are missing metadata
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { !$0.isSoftDeleted },
            sortBy: [SortDescriptor(\.id)]
        )
        // Only fetch lean thumbnail properties and avoid faulting unprojected relationships
        descriptor.propertiesToFetch = [\.id, \.title, \.typeValue, \.cachedGenres, \.lastUpdated]
        descriptor.fetchLimit = 500
        var offset = 0
        var hasMore = true

        while hasMore {
            descriptor.fetchOffset = offset
            let batch = (try? context.fetch(descriptor)) ?? []
            hasMore = batch.count == 500

            for item in batch {
                titleMap[item.id] = item.title
                let isMissing = item.lastUpdated == nil
                    || item.cachedGenres.isEmpty
                    || item.storedCast.isEmpty
                    || (item.typeValue == "TV Show" && (item.tvShowDetails == nil || (item.tvShowDetails?.seasons.isEmpty ?? true)))
                    || (item.typeValue == "Movie" && item.movieDetails == nil)
                if isMissing {
                    targetIDs.insert(item.id)
                }
            }
            offset += 500
        }

        guard !targetIDs.isEmpty else {
            AppLogger.info("✅ Backfill check: All library items have complete metadata.", logger: AppLogger.background)
            onProgress?(0, 0, "")
            return
        }

        let allIDs = Array(targetIDs)
        AppLogger.info("🎬 Backfilling metadata for \(allIDs.count) items...", logger: AppLogger.background)

        let backgroundService = BackgroundDataService(modelContainer: container)
        let batchSize = 20
        var processed = 0

        while processed < allIDs.count {
            if isThermalThrottled || (SleepManager.shared.isAsleep && !SleepManager.shared.isSleepBlocked) {
                AppLogger.warning("🌡️ Thermal throttle or sleep during library backfill. Pausing after \(processed)/\(allIDs.count) items.", logger: AppLogger.background)
                break
            }

            let chunk = Array(allIDs[processed..<min(processed + batchSize, allIDs.count)])
            let currentTitle = titleMap[chunk.first ?? ""] ?? ""
            onProgress?(processed, allIDs.count, currentTitle)

            await backgroundService.refreshMetadata(for: chunk, metadataOnly: false, force: false)
            processed += chunk.count
            onProgress?(processed, allIDs.count, currentTitle)

            // Update UI progressively
            await MainActor.run {
                MediaStateService.shared.postMediaStateChanged()
            }

            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        // Rebuild hub counts after backfill
        let sync = DiscoverySyncService(modelContainer: container)
        try? await BackgroundOperationGate.shared.performSync(container: container) {
            await sync.syncLibrary(force: true)
        }

        await MainActor.run {
            MediaStateService.shared.postMediaStateChanged()
        }
        AppLogger.info("✅ Backfill complete for \(processed)/\(allIDs.count) items.", logger: AppLogger.background)
        onProgress?(allIDs.count, allIDs.count, "")
    }


    /// Eager local-only heal for PREMIERE — Wishlist/Active/Upcoming whose S01E01 airDate has entered [-inf…+3d] should flip without opening Detail.
    func refreshStalePremiereBadges() async {
        guard !premiereRefreshInFlight else { return }
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else { return }
        guard !isThermalThrottled else { return }
        premiereRefreshInFlight = true
        defer { premiereRefreshInFlight = false }
        let context = ModelContext(container)
        let now = Date()
        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { ($0.stateValue == "Wishlist" || $0.stateValue == "Active") && $0.isSoftDeleted == false })
        descriptor.propertiesToFetch = [\.id, \.stateValue, \.storedIsUpcoming, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
        let candidates = (try? context.fetch(descriptor)) ?? []
        var toRecalc: [MediaItem] = []
        for item in candidates {
            if item.storedSmartBadgeLabel == "PREMIERE" { continue }
            // Use cachedNextAiringDate (first unwatched airDate or tv.nextEpisodeDate) if present, else fallback to releaseDate
            // For Upcoming, cachedNextAiringDate is the premiere date itself
            let nextAir = item.cachedNextAiringDate ?? item.releaseDate
            guard let air = nextAir else { continue }
            let daysSinceAir = now.timeIntervalSince(air) / 86400
            // premiereDaysWindow = -inf ... 3  (any future until 3 days post-air)
            if daysSinceAir <= 3 {
                BadgeEngine.invalidateScan(for: item.persistentModelID)
                toRecalc.append(item)
            }
        }
        guard !toRecalc.isEmpty else { return }
        AppLogger.info("🎬 Premiere heal: recalculating \(toRecalc.count) → PREMIERE candidates", logger: AppLogger.background)
        for item in toRecalc {
            item.syncCachedProperties(dirty: [.badge])
        }
        await BadgeEngine.flushBadgeChanges(container: container)
        // Intentional background batch save — premiere heal loop.
        context.saveReportingFailure()
        await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
    }

    private func providerStatusByTMDBID(in context: ModelContext) -> [Int: String] {
        var movieDesc = FetchDescriptor<MovieDetails>()
        movieDesc.propertiesToFetch = [\.tmdbID, \.status]
        var tvDesc = FetchDescriptor<TVShowDetails>()
        tvDesc.propertiesToFetch = [\.tmdbID, \.status]
        var result: [Int: String] = [:]
        for details in (try? context.fetch(movieDesc)) ?? [] {
            if let status = details.status { result[details.tmdbID] = status }
        }
        for details in (try? context.fetch(tvDesc)) ?? [] {
            if let status = details.status { result[details.tmdbID] = status }
        }
        return result
    }

    /// Rewrites show-level dates from the providers for existing rows whose
    /// stored dates are non-nil but stale. Metadata-only keeps this cheap: it
    /// does not crawl every season's episodes. If the provider fetch fails, the
    /// already-correct episode rows still heal the show locally.
    func repairStaleShowDates(cap: Int = 15, force: Bool = true) async {
        guard let container else { return }
        guard !SleepManager.shared.isAsleep, !isThermalThrottled else { return }

        let context = ModelContext(container)
        let ids = ShowDateRepairSelector.candidateIDs(in: context, now: Date(), cap: cap)
        guard !ids.isEmpty else { return }

        let service = BackgroundDataService(modelContainer: container)
        var checked = 0
        for id in ids {
            guard let tmdbID = Int(id.split(separator: "_").last ?? "") else { continue }
            if NetworkMonitor.shared.isConnected {
                _ = await service.refreshTVShow(
                    id: id,
                    tmdbID: tmdbID,
                    metadataOnly: true,
                    force: force
                )
            }
            // Always reconcile from the episode rows too. The provider may have
            // no usable next date, and this keeps a partial/failed response from
            // leaving the show-level dates untouched.
            await service.healShowDatesFromEpisodes(id: id)
            checked += 1
            if ids.count > 1 {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }

        await service.saveContext()
        lastDateRepairSummary = "Checked \(checked) title\(checked == 1 ? "" : "s")"
        AppLogger.info("📅 Show-date repair: checked \(checked) titles", logger: AppLogger.background)
        MediaStateService.shared.postMediaStateChanged()
    }

    /// One-time post-upgrade pass so existing libraries get their stale show
    /// dates rewritten without waiting for the six-hour background sync.
    private func repairStaleShowDatesIfNeeded(container: ModelContainer) async {
        let key = "staleShowDateRepairVersion"
        guard UserDefaults.standard.integer(forKey: key) < 1 else { return }

        await repairStaleShowDates(cap: 25, force: true)
        // Offline launches still heal from local episodes; leave the flag unset so
        // the next online launch can also refresh the provider dates.
        if NetworkMonitor.shared.isConnected {
            UserDefaults.standard.set(1, forKey: key)
        }
    }

    func repairMissingDates(force: Bool = true, cap: Int = 50) async {
        guard let container = container else { return }
        guard !isRepairingMissingDates else { return }
        guard !SleepManager.shared.isAsleep else { return }
        guard !isThermalThrottled else { return }
        if !NetworkMonitor.shared.isConnected {
            // The episode rows are already local; rewrite the show-level dates
            // from them rather than leaving the library stale until it is online.
            await repairStaleShowDates(cap: min(cap, 15), force: force)
            return
        }

        isRepairingMissingDates = true
        activeTaskDescription = "Repairing missing release and episode dates…"
        defer {
            isRepairingMissingDates = false
            if activeTaskDescription == "Repairing missing release and episode dates…" {
                activeTaskDescription = nil
            }
        }

        await refreshMissingAirDates(cap: cap, force: force, includeTerminated: force)

        let context = ModelContext(container)
        let recentCutoff = Date().addingTimeInterval(-.days7)
        let descriptor: FetchDescriptor<MediaItem>
        if force {
            descriptor = FetchDescriptor(
                predicate: #Predicate { $0.isSoftDeleted == false && $0.releaseDate == nil }
            )
        } else {
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.isSoftDeleted == false
                        && $0.releaseDate == nil
                        && ($0.lastUpdated == nil || $0.lastUpdated! < recentCutoff)
                }
            )
        }
        var titleDescriptor = descriptor
        titleDescriptor.propertiesToFetch = [\.id, \.title, \.typeValue, \.stateValue, \.storedIsUpcoming, \.lastUpdated]
        titleDescriptor.fetchLimit = max(cap, cap * 2)
        var candidates = (try? context.fetch(titleDescriptor)) ?? []
        if !force {
            let statusByTMDBID = providerStatusByTMDBID(in: context)
            candidates = candidates.filter { item in
                guard let tmdbIDString = item.id.split(separator: "_").last, let tmdbID = Int(tmdbIDString) else { return false }
                let type = MediaType(rawValue: item.typeValue) ?? .movie
                return MediaRefreshPolicy.shouldRefresh(
                    status: statusByTMDBID[tmdbID],
                    type: type,
                    lastUpdated: item.lastUpdated
                )
            }
        }
        let activeRaw = MediaState.activeRaw
        candidates.sort { lhs, rhs in
            if lhs.storedIsUpcoming != rhs.storedIsUpcoming { return lhs.storedIsUpcoming }
            return (lhs.stateValue == activeRaw) && !(rhs.stateValue == activeRaw)
        }
        let selectedIDs = Array(candidates.prefix(cap).map(\.id))
        guard !selectedIDs.isEmpty else {
            lastDateRepairSummary = "No titles missing dates"
            await repairStaleShowDates(cap: min(cap, 15), force: true)
            return
        }

        AppLogger.info("📅 Date repair: refreshing \(selectedIDs.count) titles missing release dates", logger: AppLogger.background)
        let service = BackgroundDataService(modelContainer: container)
        await service.refreshMetadata(for: selectedIDs, metadataOnly: false, force: force)
        lastDateRepairSummary = "Checked \(selectedIDs.count) title\(selectedIDs.count == 1 ? "" : "s")"
        await repairStaleShowDates(cap: min(cap, 15), force: true)
    }

    func refreshMissingAirDates(cap: Int = 25, force: Bool = false, includeTerminated: Bool = true) async {
        let signpostState = Self.backgroundSignposter.beginInterval("healAirDates")
        defer { Self.backgroundSignposter.endInterval("healAirDates", signpostState) }
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else { return }
        let context = ModelContext(container)
        let recentCutoff = Date().addingTimeInterval(-.days7)
        var missingAirDates = FetchDescriptor<TVEpisode>(predicate: #Predicate { $0.airDateValue == nil })
        missingAirDates.propertiesToFetch = [\.showID]
        let showIDs = Set(((try? context.fetch(missingAirDates)) ?? []).compactMap { $0.showID })
        guard !showIDs.isEmpty else { return }

        var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.typeValue == "TV Show" && $0.isSoftDeleted == false })
        descriptor.propertiesToFetch = [\.id, \.stateValue, \.storedIsUpcoming, \.lastUpdated]
        let allTV = (try? context.fetch(descriptor)) ?? []
        let statusByTMDBID: [Int: String] = includeTerminated ? [:] : providerStatusByTMDBID(in: context)
        let activeRaw = MediaState.activeRaw
        var candidates: [MediaItem] = allTV.filter { item in
            guard let tmdbIDString = item.id.split(separator: "_").last, let tmdbID = Int(tmdbIDString) else { return false }
            guard showIDs.contains(tmdbID) else { return false }
            guard force || item.lastUpdated == nil || (item.lastUpdated ?? .distantPast) < recentCutoff else { return false }
            if !includeTerminated {
                guard MediaRefreshPolicy.shouldRefresh(
                    status: statusByTMDBID[tmdbID],
                    type: .tvShow,
                    lastUpdated: item.lastUpdated
                ) else { return false }
            }
            return true
        }
        candidates.sort { lhs, rhs in
            if lhs.storedIsUpcoming != rhs.storedIsUpcoming { return lhs.storedIsUpcoming }
            return (lhs.stateValue == activeRaw) && !(rhs.stateValue == activeRaw)
        }
        if candidates.count > cap {
            candidates = Array(candidates.prefix(cap))
        }
        guard !candidates.isEmpty else { return }
        AppLogger.info("📅 Air-date heal: \(candidates.count) shows with missing episode air dates", logger: AppLogger.background)
        let service = BackgroundDataService(modelContainer: container)
        for item in candidates {
            guard let tmdbIDString = item.id.split(separator: "_").last, let tmdbID = Int(tmdbIDString) else { continue }
            _ = await service.refreshTVShow(id: item.id, tmdbID: tmdbID, metadataOnly: false, force: force)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        await service.saveContext()
        await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
    }

    func refreshStaleBadges() async {
        guard !badgeRefreshInFlight else { return }
        guard let container = container else { return }
        guard !SleepManager.shared.isAsleep else { return }
        guard !isThermalThrottled else { return }
        badgeRefreshInFlight = true
        defer { badgeRefreshInFlight = false }
        let context = ModelContext(container)
        let now = Date()
        let twoDaysAgo = now.addingTimeInterval(-TimeInterval.days2)        
        let distantFuture = Date.distantFuture
        // Phase 5 Performance: Split complex predicates to avoid compiler timeouts
        // Target 1: Upcoming -> Released (Past air date)
        let p1 = #Predicate<MediaItem> { item in
            item.storedIsUpcoming == true && 
            ((item.cachedNextAiringDate ?? distantFuture < now) ||
             (item.releaseDate ?? distantFuture < now))
        }
        
        // Target 2: SOON -> NEW (Past air date)
        let p2 = #Predicate<MediaItem> { item in
            item.storedSmartBadgeLabel == "SOON" && (item.cachedNextAiringDate ?? distantFuture < now)
        }
        
        // Target 3: NEW -> RECENT (Released > 48h ago)
        let p3 = #Predicate<MediaItem> { item in
            item.storedSmartBadgeLabel == "NEW" && 
            ((item.cachedNextAiringDate ?? distantFuture < twoDaysAgo) ||
             (item.releaseDate ?? distantFuture < twoDaysAgo))
        }

        // Target 4: badges whose meaning can lapse without a model mutation.
        // Recalculate these periodically so their time windows remain accurate.
        let finaleBadge = #Predicate<MediaItem> { $0.storedSmartBadgeLabel == "FINALE" }
        let bingeDropBadge = #Predicate<MediaItem> { $0.storedSmartBadgeLabel == "BINGE DROP" }
        let hookedBadge = #Predicate<MediaItem> { $0.storedSmartBadgeLabel == "HOOKED" }
        let behindBadge = #Predicate<MediaItem> { $0.storedSmartBadgeLabel == "BEHIND" }
        
        do {
            var d1 = FetchDescriptor<MediaItem>(predicate: p1)
            d1.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let stale1 = try context.fetch(d1)
            var d2 = FetchDescriptor<MediaItem>(predicate: p2)
            d2.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate]
            let stale2 = try context.fetch(d2)
            var d3 = FetchDescriptor<MediaItem>(predicate: p3)
            d3.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let stale3 = try context.fetch(d3)
            var finaleDescriptor = FetchDescriptor<MediaItem>(predicate: finaleBadge)
            finaleDescriptor.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let staleFinales = try context.fetch(finaleDescriptor)
            var bingeDropDescriptor = FetchDescriptor<MediaItem>(predicate: bingeDropBadge)
            bingeDropDescriptor.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let staleBingeDrops = try context.fetch(bingeDropDescriptor)
            var hookedDescriptor = FetchDescriptor<MediaItem>(predicate: hookedBadge)
            hookedDescriptor.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let staleHooked = try context.fetch(hookedDescriptor)
            var behindDescriptor = FetchDescriptor<MediaItem>(predicate: behindBadge)
            behindDescriptor.propertiesToFetch = [\.id, \.storedSmartBadgeLabel, \.cachedNextAiringDate, \.releaseDate]
            let staleBehind = try context.fetch(behindDescriptor)

            let allStale = Dictionary(
                (stale1 + stale2 + stale3 + staleFinales + staleBingeDrops + staleHooked + staleBehind)
                    .map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            ).map(\.value)
            
            if !allStale.isEmpty {
                AppLogger.info("♻️ Stale Badge Healer: Recalculating badges for \(allStale.count) transition titles...", logger: AppLogger.background)
                for item in allStale {
                    try Task.checkCancellation()
                    BadgeEngine.invalidateScan(for: item.persistentModelID)
                    item.syncCachedProperties(now: now, dirty: [.progress, .badge])
                }
                await BadgeEngine.flushBadgeChanges(container: container)
                // Intentional background batch save — stale badge healer loop.
                try context.save()

                // Broadcast to update UI
                await MainActor.run {
                    MediaStateService.shared.postMediaStateChanged()
                }
            }
        } catch {
            AppLogger.error("♻️ Badge update failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }


    // MARK: - Automated Backup

    private var lastBackupKey: String { "com.vara.mediatracker.lastAutoBackup" }
    private var lastBackupAttemptKey: String { "com.vara.mediatracker.lastAutoBackupAttempt" }

    private static var autoBackupDirectory: URL {
        (try? StoreLocation.autoBackupDirectory())
            ?? URL.applicationSupportDirectory.appendingPathComponent("AutoBackups")
    }

    private static func latestAutoBackupURL() -> URL? {
        let directory = autoBackupDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        return files
            .filter { ["json", "mtbackup"].contains($0.pathExtension) }
            .max { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left < right
            }
    }

    private static func hash(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let manifest = try? BackupArchive.manifest(from: data) { return manifest.sha256 }
        return BackupArchive.sha256(data)
    }

    /// Runs at launch, every 30 minutes while the app is open, and in the 6-hour
    /// background sync. The policy allows at most one write every five hours, and
    /// only when the payload differs from the newest backup on disk.
    private func runAutomatedBackup() async {
        await performAutomatedBackup(force: false)
    }

    func backupNow() async {
        await performAutomatedBackup(force: true)
    }

    private func performAutomatedBackup(force: Bool) async {
        guard let container else { return }
        let now = Date()
        let latestURL = Self.latestAutoBackupURL()
        let lastAttempt = UserDefaults.standard.object(forKey: lastBackupAttemptKey) as? Date

        // Cheap early exit before building the payload.
        if !force, latestURL != nil, let lastAttempt,
           now.timeIntervalSince(lastAttempt) < BackupPolicy.minimumInterval {
            return
        }

        let backup: LibraryBackup? = await Task.detached(priority: .utility) { [container] in
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<MediaItem>()
            descriptor.propertiesToFetch = [
                \.id, \.title, \.typeValue, \.stateValue, \.dateAdded, \.tasteValue, \.lastInteractionDate,
                \.posterURL, \.overview, \.backdropURL, \.releaseDate, \.lastUpdated, \.titleLogoURL,
                \.themeColorHex, \.cachedRuntime, \.cachedEpisodeRuntime, \.cachedWatchedEpisodeCount,
                \.remainingEpisodesCount, \.cachedLanguage, \.cachedNetwork, \.cachedNetworkLogoPath, \.mood
            ]
            let items = (try? context.fetch(descriptor)) ?? []
            guard !items.isEmpty else { return nil }

            return LibraryBackupBuilder.build(items: items, context: context)
        }.value

        guard let backup else { return }

        let payload: Data
        do {
            payload = try LibraryBackupBuilder.encode(backup)
        } catch {
            AppLogger.error("Could not encode backup: \(error.localizedDescription)", logger: AppLogger.data)
            return
        }
        let newHash = BackupArchive.sha256(payload)
        let latestHash = latestURL.flatMap { Self.hash(of: $0) }

        switch BackupPolicy.decide(
            now: now,
            lastAttempt: lastAttempt,
            hasExistingBackup: latestURL != nil,
            latestHash: latestHash,
            newHash: newHash,
            force: force
        ) {
        case .tooSoon:
            return

        case .unchanged:
            UserDefaults.standard.set(now, forKey: lastBackupAttemptKey)
            AppLogger.info("⏭️ Backup skipped — library unchanged since the last one", logger: AppLogger.data)

        case .write:
            do {
                let archive = try BackupArchive.encode(
                    payload: payload,
                    itemCount: backup.items.count,
                    collectionCount: backup.collections?.count ?? 0,
                    cycleCount: backup.watchCycles?.count ?? 0,
                    eventCount: backup.watchEvents?.count ?? 0
                )
                let wrote = await LibraryImportExportService.shared.automatedBackup(archiveData: archive)
                guard wrote else { return }
                UserDefaults.standard.set(now, forKey: lastBackupKey)
                UserDefaults.standard.set(now, forKey: lastBackupAttemptKey)
            } catch {
                AppLogger.error("Automated backup failed: \(error.localizedDescription)", logger: AppLogger.data)
            }
        }
    }
}
