import Foundation
import SwiftData
import SQLite3
import os
#if os(macOS)
import AppKit
#endif

/// Encapsulates one-shot and versioned data migrations away from the runtime scheduler.
enum DatabaseMigrations {

    static func runAllIfNeeded(container: ModelContainer) async {
        await runPosterColorMigrationV7IfNeeded(container: container)
        await runWatchProviderMigrationIfNeeded(container: container)
        await runNetworkKindMigrationIfNeeded(container: container)
        await migrateWatchDatesFromLegacyStoreIfNeeded(container: container)
        await reconcileSplitEpisodeWatchDatesIfNeeded(container: container)
        await runGenreDeconstructionIfNeeded(container: container)
        await runSearchableLanguageIfNeeded(container: container)
        await runTasteCanonicalizationIfNeeded(container: container)
        await deduplicateCollectionsIfNeeded(container: container)
        // The pre-open index pass cannot install the unique collection-id index
        // while legacy duplicates exist. Retry now that the merge has run; if the
        // dedupe gate was busy this is a no-op and the next launch retries.
        if let storeURL = maintenanceStoreURL() {
            StoreIndexRepair.ensureCollectionUniqueness(at: storeURL)
        }
        await runWatchHistoryBackfillIfNeeded(container: container)
        await runWatchHistoryRepairIfNeeded(container: container)
        await runWatchHistoryDedupIfNeeded(container: container)
        await runImportedMovieEventRepairIfNeeded(container: container)
        await runFirstWatchedDateBackfillIfNeeded(container: container)
        await prunePersistentHistoryIfNeeded(container: container)
        await pruneSeasonCastToTop12IfNeeded(container: container)
        await pruneCastMembersToTop15IfNeeded(container: container)
        await pruneStaleSearchCacheIfNeeded(container: container)
        await vacuumDatabaseIfNeeded(container: container)
    }

    /// v7: re-extracts the premium poster palette (primary/secondary/muted) for every item.
    /// Supersedes earlier v6 migrations in a single pass.
    static func runPosterColorMigrationV7IfNeeded(container: ModelContainer) async {
        let currentVersion = UserDefaults.standard.integer(forKey: "colorExtractionVersion")
        guard currentVersion < 7 else { return }

        let extractionVersionKey = "colorExtractionVersion"
        let batchSize = 50
        let interBatchSleepNs: UInt64 = 250_000_000

        do {
            try await BackgroundOperationGate.shared.performExtract(label: "posterColorMigrationV7", container: container) {
                let context = ModelContext(container)

                var descriptor = FetchDescriptor<MediaItem>(
                    sortBy: [SortDescriptor(\.lastInteractionDate, order: .reverse)]
                )
                descriptor.propertiesToFetch = [
                    \.id, \.posterURL, \.themeColorHex, \.themeColorSourceURL,
                    \.themeSecondaryColorHex, \.themeMutedColorHex, \.lastInteractionDate
                ]
                let allItems = try context.fetch(descriptor)

                var processed = 0
                let total = allItems.count
                AppLogger.info("🎨 Poster color migration v7 starting: \(total) items", logger: AppLogger.background)

                for item in allItems {
                    try Task.checkCancellation()
                    guard !item.isDeleted else { continue }
                    guard let poster = item.posterURL, let url = URL(string: poster) else { continue }

                    var cgImage: CGImage?
                    if let cached = await ImageCache.shared.get(forKey: poster, targetSize: .thumbSmall) {
                        cgImage = cached.image
                    } else if let (data, _) = try? await ImageCache.shared.imageSession.data(from: url),
                              let image = NSImage(data: data) {
                        cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    }

                    if let cgImage {
                        let palette = await ColorExtractor.extractThemePalette(from: cgImage)
                        item.themeColorHex = palette.primary.toHex()
                        item.themeSecondaryColorHex = palette.secondary.toHex()
                        item.themeMutedColorHex = palette.muted.toHex()
                        item.themeColorSourceURL = poster
                    }

                    processed += 1
                    if processed % batchSize == 0 {
                        try context.save()
                        try await Task.sleep(nanoseconds: interBatchSleepNs)
                    }
                }

                try context.save()
                UserDefaults.standard.set(7, forKey: extractionVersionKey)
                AppLogger.info("🎨 Poster color migration v7 complete: \(processed) items", logger: AppLogger.background)
            }
        } catch {
            AppLogger.error("🎨 Poster color migration v7 failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// One-shot migration: loads watch providers from local cache files into SwiftData attributes.
    static func runWatchProviderMigrationIfNeeded(container: ModelContainer) async {
        let migrationVersionKey = "watchProviderMigrationVersion"
        let currentVersion = UserDefaults.standard.integer(forKey: migrationVersionKey)
        guard currentVersion < 3 else { return }

        if currentVersion < 2 {
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<MediaItem>()
            descriptor.propertiesToFetch = [\.id, \.typeValue, \.cachedWatchProviders]
            let allItems: [MediaItem]
            do {
                allItems = try context.fetch(descriptor)
            } catch {
                // Leave the version unset so the next launch retries instead of
                // treating a failed read as "nothing to migrate".
                AppLogger.error("📦 Watch Provider migration v2 fetch failed: \(error.localizedDescription)", logger: AppLogger.background)
                return
            }

            if allItems.isEmpty {
                UserDefaults.standard.set(2, forKey: migrationVersionKey)
            } else {
                AppLogger.info("📦 Watch Provider migration v2 starting for \(allItems.count) items...", logger: AppLogger.background)
                var migratedCount = 0
                for item in allItems {
                    guard !Task.isCancelled else { return }
                    if !item.cachedWatchProviders.isEmpty { continue }
                    guard let tmdbIDString = item.id.split(separator: "_").last,
                          let tmdbID = Int(tmdbIDString) else { continue }
                    let type = item.type ?? .movie
                    let providers = await APIClient.shared.fetchWatchProviders(tmdbID: tmdbID, type: type)
                    if !providers.isEmpty {
                        item.cachedWatchProviders = providers.map { $0.name }
                        migratedCount += 1
                    }
                }

                if migratedCount > 0 {
                    do {
                        try context.save()
                    } catch {
                        AppLogger.error("📦 Watch Provider migration v2 save failed: \(error.localizedDescription)", logger: AppLogger.background)
                        return
                    }
                    AppLogger.info("📦 Watch Provider migration v2 completed: migrated \(migratedCount) items", logger: AppLogger.background)
                    let sync = DiscoverySyncService(modelContainer: container)
                    await sync.syncLibrary(force: true)
                    await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
                }
                UserDefaults.standard.set(2, forKey: migrationVersionKey)
            }
        }

        // v3 migration: backfill items still missing providers (batched)
        do {
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<MediaItem>()
            descriptor.propertiesToFetch = [\.id, \.typeValue, \.cachedWatchProviders]
            descriptor.fetchLimit = 500

            var allNeedsBackfill: [MediaItem] = []
            var offset = 0
            var hasMore = true

            while hasMore {
                descriptor.fetchOffset = offset
                let batch = try context.fetch(descriptor)
                hasMore = batch.count == 500
                allNeedsBackfill.append(contentsOf: batch.filter { $0.cachedWatchProviders.isEmpty })
                offset += 500
            }

            guard !allNeedsBackfill.isEmpty else {
                AppLogger.info("📦 Watch Provider migration v3: all items already have providers", logger: AppLogger.background)
                UserDefaults.standard.set(3, forKey: migrationVersionKey)
                return
            }

            AppLogger.info("📦 Watch Provider migration v3 starting: \(allNeedsBackfill.count) items need backfill...", logger: AppLogger.background)

            let batchSize = 50
            var migratedCount = 0
            var processed = 0

            for item in allNeedsBackfill {
                guard !Task.isCancelled else { return }
                guard let tmdbIDString = item.id.split(separator: "_").last,
                      let tmdbID = Int(tmdbIDString) else { continue }
                let type = item.type ?? .movie
                let providers = await APIClient.shared.fetchWatchProviders(tmdbID: tmdbID, type: type)
                if !providers.isEmpty {
                    item.cachedWatchProviders = providers.map { $0.name }
                    migratedCount += 1
                }
                processed += 1
                if processed % batchSize == 0 {
                    try context.save()
                    AppLogger.info("📦 Watch Provider migration v3 progress: \(processed)/\(allNeedsBackfill.count) (\(migratedCount) migrated)", logger: AppLogger.background)
                }
            }

            try context.save()
            AppLogger.info("📦 Watch Provider migration v3 completed: \(migratedCount)/\(allNeedsBackfill.count) items migrated", logger: AppLogger.background)

            if migratedCount > 0 {
                let sync = DiscoverySyncService(modelContainer: container)
                await sync.syncLibrary(force: true)
                await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
            }

            UserDefaults.standard.set(3, forKey: migrationVersionKey)
        } catch {
            AppLogger.error("📦 Watch Provider migration v3 failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// One-shot migration: backfill NetworkEntity.kind based on item types
    static func runNetworkKindMigrationIfNeeded(container: ModelContainer) async {
        let migrationVersionKey = "networkKindMigrationVersion"
        let currentVersion = UserDefaults.standard.integer(forKey: migrationVersionKey)
        guard currentVersion < 1 else { return }

        let context = ModelContext(container)

        do {
            var networkKindCounts: [String: (network: Int, studio: Int)] = [:]
            var itemDesc = FetchDescriptor<MediaItem>()
            itemDesc.propertiesToFetch = [\.cachedNetwork, \.typeValue]
            itemDesc.fetchLimit = 500
            var itemOffset = 0
            var hasMoreItems = true

            while hasMoreItems {
                itemDesc.fetchOffset = itemOffset
                let batch = try context.fetch(itemDesc)
                hasMoreItems = batch.count == 500

                for item in batch {
                    guard let rawName = item.cachedNetwork else { continue }
                    let names = rawName.commaSeparatedValues
                    let isMovie = item.typeValue == "Movie"
                    for name in names where !name.isEmpty {
                        var counts = networkKindCounts[name] ?? (network: 0, studio: 0)
                        if isMovie { counts.studio += 1 } else { counts.network += 1 }
                        networkKindCounts[name] = counts
                    }
                }
                itemOffset += 500
            }

            var entityDesc = FetchDescriptor<NetworkEntity>()
            entityDesc.propertiesToFetch = [\.name, \.kind]
            let entities = try context.fetch(entityDesc)
            var updated = 0
            for entity in entities {
                if let counts = networkKindCounts[entity.name] {
                    let newKind = counts.studio > counts.network ? "studio" : "network"
                    if entity.kind != newKind {
                        entity.kind = newKind
                        updated += 1
                    }
                }
            }

            if updated > 0 {
                try context.save()
                AppLogger.info("🏷️ Network kind migration: updated \(updated) entities", logger: AppLogger.background)
                let sync = DiscoverySyncService(modelContainer: container)
                await sync.syncLibrary(force: true)
                await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
            }

            UserDefaults.standard.set(1, forKey: migrationVersionKey)
        } catch {
            // No done-flag on a failed read or save: the migration retries next launch.
            AppLogger.error("🏷️ Network kind migration failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// One-shot migration: pulls real watch dates out of legacy store backup.
    ///
    /// `legacyStoreURL` exists so tests (and a future repair UI) can point at a
    /// specific file; production always uses the historical location.
    static func migrateWatchDatesFromLegacyStoreIfNeeded(
        container: ModelContainer,
        legacyStoreURL: URL? = nil
    ) async {
        let flag = "watchDatesMigrationV1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        let legacyPath = legacyStoreURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/default_store_backup_rewatch/default.store")

        guard FileManager.default.fileExists(atPath: legacyPath.path) else {
            UserDefaults.standard.set(true, forKey: flag)
            return
        }

        let path = legacyPath.path
        let (itemDates, episodeDates) = await Task.detached(priority: .utility) {
            (readLastInteractionDates(from: path), readEpisodeWatchDates(from: path))
        }.value

        // nil distinguishes "could not read the legacy store" from "read it and
        // there was nothing to restore". Only the latter may set the done-flag.
        guard let itemDates, let episodeDates else {
            AppLogger.warning("📅 Watch-dates migration: legacy store was unreadable; will retry", logger: AppLogger.background)
            return
        }

        guard !itemDates.isEmpty || !episodeDates.isEmpty else {
            UserDefaults.standard.set(true, forKey: flag)
            return
        }

        let context = ModelContext(container)
        do {
            if !itemDates.isEmpty {
                var itemDesc = FetchDescriptor<MediaItem>()
                itemDesc.propertiesToFetch = [\.id]
                let items = try context.fetch(itemDesc)
                var updated = 0
                for item in items {
                    if let date = itemDates[item.id] {
                        item.lastInteractionDate = date
                        updated += 1
                    }
                }
                if updated > 0 { AppLogger.info("📅 Watch-dates migration: restored \(updated) items", logger: AppLogger.background) }
            }

            if !episodeDates.isEmpty {
                var epDesc = FetchDescriptor<TVEpisode>()
                epDesc.propertiesToFetch = [\.uniqueID, \.isWatched, \.lastWatchedDate, \.watchedDate]
                let episodes = try context.fetch(epDesc)
                var updated = 0
                for ep in episodes where ep.isWatched {
                    if let uid = ep.uniqueID, let date = episodeDates[uid] {
                        ep.lastWatchedDate = date
                        ep.watchedDate = date
                        updated += 1
                    }
                }
                if updated > 0 { AppLogger.info("📅 Watch-dates migration: restored \(updated) episodes", logger: AppLogger.background) }
            }

            try context.save()
        } catch {
            AppLogger.error("📅 Watch-dates migration failed: \(error.localizedDescription)", logger: AppLogger.background)
            return
        }
        await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
        UserDefaults.standard.set(true, forKey: flag)
    }

    private static func readLastInteractionDates(from path: String) -> [String: Date]? {
        readDates(path: path, query: "SELECT ZID, ZLASTINTERACTIONDATE FROM ZMEDIAITEM WHERE ZLASTINTERACTIONDATE IS NOT NULL")
    }

    private static func readEpisodeWatchDates(from path: String) -> [String: Date]? {
        readDates(path: path, query: "SELECT ZUNIQUEID, ZLASTWATCHEDDATE FROM ZTVEPISODE WHERE ZLASTWATCHEDDATE IS NOT NULL")
    }

    /// Returns nil when the file cannot be opened, the query cannot be prepared,
    /// or stepping fails — a partial read must not look like a complete one.
    static func readDates(path: String, query: String) -> [String: Date]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        var result: [String: Date] = [:]
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            if let idC = sqlite3_column_text(stmt, 0) {
                let id = String(cString: idC)
                let ts = sqlite3_column_double(stmt, 1)
                if ts > 0 {
                    result[id] = Date(timeIntervalSinceReferenceDate: ts)
                }
            }
            rc = sqlite3_step(stmt)
        }
        return rc == SQLITE_DONE ? result : nil
    }

    /// Reconciles newly split 2-part episodes (e.g. from TVMaze/TMDB expansions) so that
    /// recently marked split parts inherit the original watch timestamp of their preceding episode part.
    static func reconcileSplitEpisodeWatchDatesIfNeeded(container: ModelContainer) async {
        let flag = "hasReconciledSplitEpisodeWatchDates_v1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<TVEpisode>()
        descriptor.propertiesToFetch = [\.showID, \.seasonNumber, \.episodeNumber, \.name, \.isWatched, \.lastWatchedDate, \.watchedDate]
        guard let allEpisodes = try? context.fetch(descriptor) else { return }

        let watchedEpisodes = allEpisodes.filter { $0.isWatched }
        guard !watchedEpisodes.isEmpty else { return }

        // Group by (showID, seasonNumber)
        var episodesByShowSeason: [String: [TVEpisode]] = [:]
        for ep in watchedEpisodes {
            guard let showID = ep.showID else { continue }
            let key = "\(showID)_\(ep.seasonNumber)"
            episodesByShowSeason[key, default: []].append(ep)
        }

        let recentCutoff = Date().addingTimeInterval(-2 * 3600) // Marked in the last 2 hours
        var updatedCount = 0

        for (_, list) in episodesByShowSeason {
            let sorted = list.sorted { $0.episodeNumber < $1.episodeNumber }
            for (idx, ep) in sorted.enumerated() where idx > 0 {
                // If this episode has a recent watch date, but the preceding episode has an older historical watch date
                if let epDate = ep.lastWatchedDate, epDate > recentCutoff {
                    let prevEp = sorted[idx - 1]
                    if let prevDate = prevEp.lastWatchedDate, prevDate <= recentCutoff {
                        ep.lastWatchedDate = prevDate
                        ep.watchedDate = prevDate
                        updatedCount += 1
                    }
                }
            }
        }

        if updatedCount > 0 {
            do {
                try context.save()
                AppLogger.info("📅 Reconciled \(updatedCount) split 2-part episode watch dates with their preceding parts.", logger: AppLogger.background)
                await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
            } catch {
                AppLogger.error("📅 Split episode watch date migration failed to save: \(error)", logger: AppLogger.background)
                return
            }
        }

        UserDefaults.standard.set(true, forKey: flag)
    }

    /// Phase 6: Genre Deconstruction Migration
    static func runGenreDeconstructionIfNeeded(container: ModelContainer) async {
        let flag = UserDefaultsKeys.genreDeconstructionV1.rawValue
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(
                label: "genreMigration", container: container
            ) {
                let service = BackgroundDataService(modelContainer: container)
                try await service.performLibraryHeal()
            }
            // Skipped because another operation owns the store: retry next launch.
            guard didRun else { return }
            UserDefaults.standard.set(true, forKey: flag)
        } catch {
            AppLogger.error("Genre deconstruction migration failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Phase 8: Searchable language migration
    static func runSearchableLanguageIfNeeded(container: ModelContainer) async {
        let flag = UserDefaultsKeys.searchableLanguageV1.rawValue
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(
                label: "searchableLanguage", container: container
            ) {
                let service = BackgroundDataService(modelContainer: container)
                try await service.performSearchableLanguageMigration()
            }
            guard didRun else { return }
            UserDefaults.standard.set(true, forKey: flag)
        } catch {
            AppLogger.error("Searchable-language migration failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Rewrites legacy taste spellings to the canonical vocabulary.
    ///
    /// Android used to store and push "Loved"/"Liked"/"Disliked" while `TasteValue` only knows
    /// "Love"/"Like"/"Dislike". Those rows read as `nil` through the enum and — worse — were
    /// invisible to the Loved filters, the badge gates and the affinity maths, which all compare
    /// raw strings inside `#Predicate` where no normalising call is possible. Healing the stored
    /// values keeps every one of those comparisons correct; the sync now canonicalises on both
    /// the pull and the push so the fix propagates to the cloud on the next sync.
    static func runTasteCanonicalizationIfNeeded(container: ModelContainer) async {
        let flag = UserDefaultsKeys.tasteCanonicalizationV1.rawValue
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(
                label: "tasteCanonicalization", container: container
            ) {
                let context = ModelContext(container)
                let legacy = ["Loved", "Liked", "Disliked"]
                let descriptor = FetchDescriptor<MediaItem>(
                    predicate: #Predicate<MediaItem> { item in legacy.contains(item.tasteValue) }
                )
                let items = try context.fetch(descriptor)
                guard !items.isEmpty else { return }
                for item in items {
                    item.tasteValue = TasteValue.canonicalRaw(item.tasteValue)
                }
                context.saveReportingFailure()
                AppLogger.data.info("Canonicalised \(items.count, privacy: .public) legacy taste value(s)")
            }
            guard didRun else { return }
            UserDefaults.standard.set(true, forKey: flag)
        } catch {
            AppLogger.error("Taste canonicalisation migration failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Idempotent repair for duplicate collection UUIDs created by a cloud race.
    ///
    /// SwiftData cannot express a staged unique constraint while both schema versions
    /// share one model class, so the invariant is enforced by the unique index that
    /// `StoreIndexRepair` adds. That index can only be added after duplicates are
    /// gone, so this pass deliberately runs on every launch instead of behind a
    /// one-shot flag: a flag set before a later duplicate appeared would leave the
    /// store permanently unable to enforce uniqueness.
    ///
    /// The keeper is the oldest row; membership, seen-state, pinning and notes are
    /// unioned into it.
    static func deduplicateCollectionsIfNeeded(container: ModelContainer) async {
        do {
            _ = try await BackgroundOperationGate.shared.performHealIfIdle(
                label: "collectionDedupe", container: container
            ) {
                let context = ModelContext(container)
                let merged = try Self.deduplicateCollections(in: context)
                if merged > 0 {
                    AppLogger.info("Merged \(merged) duplicate collection(s)", logger: AppLogger.data)
                }
            }
        } catch {
            AppLogger.error("Collection dedupe failed: \(error.localizedDescription)", logger: AppLogger.data)
        }
    }

    /// Merges rows that share a `MediaCollection.id` into the oldest one.
    /// Returns the number of rows deleted.
    @discardableResult
    static func deduplicateCollections(in context: ModelContext) throws -> Int {
        let descriptor = FetchDescriptor<MediaCollection>(
            sortBy: [SortDescriptor(\MediaCollection.updatedAt, order: .forward)]
        )
        let collections = try context.fetch(descriptor)

        var keepers: [UUID: MediaCollection] = [:]
        var duplicates: [MediaCollection] = []

        for collection in collections {
            guard let keeper = keepers[collection.id] else {
                keepers[collection.id] = collection
                continue
            }

            let existingItemIDs = Set(keeper.items.map(\.id))
            for item in collection.items where !existingItemIDs.contains(item.id) {
                keeper.items.append(item)
            }

            let existingCompleted = Set(keeper.completedItemIDs)
            keeper.completedItemIDs += collection.completedItemIDs.filter { !existingCompleted.contains($0) }
            keeper.isPinned = keeper.isPinned || collection.isPinned
            if (keeper.notes ?? "").isEmpty, let notes = collection.notes, !notes.isEmpty {
                keeper.notes = notes
            }
            let keeperDate = keeper.updatedAt ?? .distantPast
            let duplicateDate = collection.updatedAt ?? .distantPast
            if duplicateDate > keeperDate { keeper.updatedAt = collection.updatedAt }

            duplicates.append(collection)
        }

        guard !duplicates.isEmpty else { return 0 }
        for duplicate in duplicates { context.delete(duplicate) }
        context.saveReportingFailure()
        return duplicates.count
    }

    /// Backfills the durable first-watch dates (`TVEpisode.firstWatchedDate`,
    /// `MediaItem.firstWatchedAt`) for rows that predate them, using the
    /// earliest still-active `WatchEvent` per episode. Rewatching had been
    /// overwriting the episode-level projection, so the ledger is the only place
    /// the original dates still exist.
    static func runFirstWatchedDateBackfillIfNeeded(container: ModelContainer) async {
        let versionKey = "firstWatchedDateBackfillVersion"
        guard UserDefaults.standard.integer(forKey: versionKey) < 3 else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "firstWatchedDateBackfill", container: container) {
                let context = ModelContext(container)

                // Earliest active occurrence per episode, and per title for movies.
                // Keyed on the episode's unique ID rather than a derived media ID so
                // it does not depend on the "tv_<id>" id convention.
                var earliestByEpisode: [String: Date] = [:]
                var earliestByMedia: [String: Date] = [:]
                var eventDescriptor = FetchDescriptor<WatchEvent>(
                    predicate: #Predicate<WatchEvent> { $0.voidedAt == nil }
                )
                eventDescriptor.propertiesToFetch = [\.mediaID, \.episodeID, \.watchedAt]
                for event in try context.fetch(eventDescriptor) {
                    if let current = earliestByMedia[event.mediaID] {
                        if event.watchedAt < current { earliestByMedia[event.mediaID] = event.watchedAt }
                    } else {
                        earliestByMedia[event.mediaID] = event.watchedAt
                    }
                    guard let episodeID = event.episodeID else { continue }
                    if let current = earliestByEpisode[episodeID] {
                        if event.watchedAt < current { earliestByEpisode[episodeID] = event.watchedAt }
                    } else {
                        earliestByEpisode[episodeID] = event.watchedAt
                    }
                }

                // Episodes first. Deliberately not filtered on `isWatched`: a
                // rewatch clears that projection, so episodes waiting in the
                // current cycle would be skipped even though the ledger still
                // knows when they were first watched.
                // Not filtered on `firstWatchedDate == nil`: a pre-existing value can
                // have been pinned to a rewatch date by a sync that ran before this
                // migration, and the ledger knows the earlier truth. Idempotent —
                // only ever moves a date earlier.
                let episodeDescriptor = FetchDescriptor<TVEpisode>()
                var healedEpisodes = 0
                for episode in try context.fetch(episodeDescriptor) {
                    let ledger = episode.uniqueID.flatMap { earliestByEpisode[$0] }
                    let candidate = ledger ?? episode.firstWatchedDate
                        ?? episode.watchedDate
                        ?? episode.lastWatchedDate
                    guard let candidate else { continue }
                    if let existing = episode.firstWatchedDate, existing <= candidate { continue }
                    episode.firstWatchedDate = candidate
                    healedEpisodes += 1
                }

                // Titles second. Resolved with direct queries rather than by walking
                // `item.tvShowDetails -> seasons -> episodes`: relationship traversal
                // from this background context returned nothing for large shows, so
                // their title-level date was silently skipped. Episodes are grouped by
                // `showID`, which is the same key the events already use.
                var earliestByShowID: [Int: Date] = [:]
                var showIDDescriptor = FetchDescriptor<TVEpisode>()
                showIDDescriptor.propertiesToFetch = [\.showID, \.firstWatchedDate]
                for episode in try context.fetch(showIDDescriptor) {
                    guard let showID = episode.showID, let date = episode.firstWatchedDate else { continue }
                    if let current = earliestByShowID[showID] {
                        if date < current { earliestByShowID[showID] = date }
                    } else {
                        earliestByShowID[showID] = date
                    }
                }

                // Rewatch counts predate the denormalized field, so derive them from
                // the cycles that already exist.
                var rewatchCounts: [String: Int] = [:]
                for cycle in try context.fetch(FetchDescriptor<WatchCycle>()) where cycle.isRewatch {
                    rewatchCounts[cycle.mediaID, default: 0] += 1
                }
                var healedRewatchCounts = 0

                let itemDescriptor = FetchDescriptor<MediaItem>()
                var healedItems = 0
                var repairedIDs: [String] = []
                for item in try context.fetch(itemDescriptor) {
                    if let counted = rewatchCounts[item.id], item.rewatchCount != counted {
                        item.rewatchCount = counted
                        healedRewatchCounts += 1
                    }
                    let before = item.firstWatchedAt
                    if item.type == .tvShow {
                        let tmdbID = item.id.split(separator: "_").last.flatMap { Int($0) }
                        guard let candidate = tmdbID.flatMap({ earliestByShowID[$0] }) ?? earliestByMedia[item.id]
                        else { continue }
                        item.recordFirstWatchIfNeeded(candidate)
                    } else {
                        guard item.state == .completed else { continue }
                        let fallback = item.lastStateChangeDate ?? item.lastInteractionDate ?? item.dateAdded
                        guard let candidate = earliestByMedia[item.id] ?? fallback else { continue }
                        item.recordFirstWatchIfNeeded(candidate)
                    }
                    if item.firstWatchedAt != before {
                        healedItems += 1
                        repairedIDs.append(item.id)
                    }
                }

                try context.save()
                AppLogger.info("🕰️ First-watch date backfill: \(healedEpisodes) episodes, \(healedItems) titles, \(healedRewatchCounts) rewatch counts", logger: AppLogger.background)
                if !repairedIDs.isEmpty {
                    AppLogger.info("🕰️ Titles repaired: \(repairedIDs.joined(separator: ", "))", logger: AppLogger.background)
                }

                // The main context still holds the pre-migration value in memory and
                // writes it back over this repair on its next save, which is how a
                // pinned rewatch date survived the previous pass. Re-apply the same
                // min-only correction there so the in-memory value is correct and any
                // later save persists the fix rather than clobbering it.
                let repaired = repairedIDs
                let counts = rewatchCounts
                await MainActor.run {
                    guard let mainContext = DataService.modelContainer?.mainContext else { return }
                    for mediaID in repaired {
                        var itemDescriptor = FetchDescriptor<MediaItem>(
                            predicate: #Predicate { $0.id == mediaID }
                        )
                        itemDescriptor.fetchLimit = 1
                        guard let live = try? mainContext.fetch(itemDescriptor).first else { continue }
                        if let counted = counts[mediaID] { live.rewatchCount = counted }

                        let candidate: Date?
                        if live.type == .tvShow,
                           let showID = Int(live.id.split(separator: "_").last ?? "") {
                            var episodeDescriptor = FetchDescriptor<TVEpisode>(
                                predicate: #Predicate { $0.showID == showID && $0.firstWatchedDate != nil }
                            )
                            episodeDescriptor.propertiesToFetch = [\.firstWatchedDate]
                            candidate = ((try? mainContext.fetch(episodeDescriptor)) ?? [])
                                .compactMap(\.firstWatchedDate)
                                .min()
                        } else {
                            var eventDescriptor = FetchDescriptor<WatchEvent>(
                                predicate: #Predicate { $0.mediaID == mediaID && $0.voidedAt == nil }
                            )
                            eventDescriptor.propertiesToFetch = [\.watchedAt]
                            candidate = ((try? mainContext.fetch(eventDescriptor)) ?? [])
                                .map(\.watchedAt)
                                .min()
                        }
                        if let candidate { live.recordFirstWatchIfNeeded(candidate) }
                    }
                    MediaStateService.shared.postMediaStateChanged()
                }
            }
            guard didRun else { return }
            UserDefaults.standard.set(3, forKey: versionKey)
        } catch {
            AppLogger.error("First-watch date backfill failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    static func runWatchHistoryBackfillIfNeeded(container: ModelContainer) async {
        let versionKey = UserDefaultsKeys.watchHistoryBackfillV1.rawValue
        guard UserDefaults.standard.integer(forKey: versionKey) < 1 else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "watchHistoryBackfill", container: container) {
                let context = ModelContext(container)
                var itemDescriptor = FetchDescriptor<MediaItem>()
                itemDescriptor.propertiesToFetch = [
                    \.id, \.typeValue, \.stateValue, \.dateAdded,
                    \.lastInteractionDate, \.lastStateChangeDate, \.cachedRuntime
                ]
                let items = try context.fetch(itemDescriptor)
                let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                let validMediaIDs = Set(itemsByID.keys)
                let allCycles = try context.fetch(FetchDescriptor<WatchCycle>())
                let allEvents = try context.fetch(FetchDescriptor<WatchEvent>())
                for cycle in allCycles where !validMediaIDs.contains(cycle.mediaID) {
                    context.delete(cycle)
                }
                for event in allEvents where !validMediaIDs.contains(event.mediaID) {
                    context.delete(event)
                }
                let remainingCycles = try context.fetch(FetchDescriptor<WatchCycle>())
                let existingMediaIDs = Set(remainingCycles.map(\.mediaID))

                for item in items where item.type == .movie && item.state == .completed && !existingMediaIDs.contains(item.id) {
                    let date = item.lastStateChangeDate ?? item.lastInteractionDate ?? item.dateAdded ?? Date()
                    let cycle = WatchCycle(
                        mediaID: item.id,
                        kind: .movie,
                        startedAt: date,
                        completedAt: date,
                        state: .completed,
                        isBackfilled: true,
                        isComplete: true
                    )
                    context.insert(cycle)
                    let key = "\(cycle.id.uuidString):movie"
                    context.insert(WatchEvent(
                        cycleID: cycle.id,
                        mediaID: item.id,
                        watchedAt: date,
                        source: .migration,
                        runtimeMinutes: item.cachedRuntime,
                        deduplicationKey: key,
                        isBackfilled: true
                    ))
                }

                var episodeDescriptor = FetchDescriptor<TVEpisode>(predicate: #Predicate { $0.isWatched })
                episodeDescriptor.propertiesToFetch = [
                    \.showID, \.uniqueID, \.seasonNumber, \.episodeNumber,
                    \.watchedDate, \.lastWatchedDate, \.runtime
                ]
                let watchedEpisodes = try context.fetch(episodeDescriptor)
                let groupedEpisodes: [Int: [(showID: Int, episode: TVEpisode)]] = Dictionary(
                    grouping: watchedEpisodes.compactMap { episode -> (showID: Int, episode: TVEpisode)? in
                        guard let showID = episode.showID else { return nil }
                        return (showID, episode)
                    },
                    by: { $0.showID }
                )

                for (showID, entries) in groupedEpisodes {
                    let mediaID = "tv_\(showID)"
                    guard let item = itemsByID[mediaID], !existingMediaIDs.contains(mediaID) else { continue }
                    let episodes = entries.map(\.episode)
                    let dates = episodes.compactMap { $0.watchedDate ?? $0.lastWatchedDate }
                    let start = dates.min() ?? item.lastInteractionDate ?? item.dateAdded ?? Date()
                    let end = dates.max()
                    let completed = item.state == .completed
                    let cycle = WatchCycle(
                        mediaID: mediaID,
                        kind: .tvShow,
                        startedAt: start,
                        completedAt: completed ? end : nil,
                        state: completed ? .completed : .active,
                        isBackfilled: true,
                        isComplete: completed
                    )
                    context.insert(cycle)

                    for episode in episodes {
                        let episodeID = episode.uniqueID ?? "\(mediaID)_\(episode.seasonNumber)_\(episode.episodeNumber)"
                        let key = "\(cycle.id.uuidString):\(episodeID)"
                        context.insert(WatchEvent(
                            cycleID: cycle.id,
                            mediaID: mediaID,
                            episodeID: episodeID,
                            watchedAt: episode.watchedDate ?? episode.lastWatchedDate ?? start,
                            source: .migration,
                            runtimeMinutes: episode.runtime,
                            deduplicationKey: key,
                            isBackfilled: true
                        ))
                    }
                }

                try context.save()
            }
            guard didRun else { return }
            UserDefaults.standard.set(1, forKey: versionKey)
            await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
        } catch {
            AppLogger.error("Watch history backfill failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Removes duplicate active `WatchEvent` rows for the same (cycle, episode).
    /// The v1 repair ran once and predates these, and closing a rewatch cycle
    /// used to append a second event per episode, so affected titles need a
    /// dedicated pass. The earliest occurrence is kept.
    static func runWatchHistoryDedupIfNeeded(container: ModelContainer) async {
        let versionKey = UserDefaultsKeys.watchHistoryDedupV1.rawValue
        guard UserDefaults.standard.integer(forKey: versionKey) < 1 else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "watchHistoryDedup", container: container) {
                let context = ModelContext(container)
                let cycles = try context.fetch(FetchDescriptor<WatchCycle>())
                let validCycleIDs = Set(cycles.map(\.id))
                var events = try context.fetch(FetchDescriptor<WatchEvent>())
                // Oldest first so the survivor for each (cycle, episode) is the
                // original occurrence rather than an arbitrary fetch order.
                events.sort { $0.watchedAt < $1.watchedAt }

                var seen = Set<String>()
                var removed = 0
                for event in events {
                    guard validCycleIDs.contains(event.cycleID) else {
                        context.delete(event)
                        removed += 1
                        continue
                    }
                    guard event.isActive else { continue }
                    let key = "\(event.cycleID.uuidString)|\(event.episodeID ?? "movie")"
                    if !seen.insert(key).inserted {
                        context.delete(event)
                        removed += 1
                    }
                }
                if removed > 0 {
                    try context.save()
                    AppLogger.info("🧹 Watch history dedup removed \(removed) duplicate events", logger: AppLogger.background)
                }
            }
            guard didRun else { return }
            UserDefaults.standard.set(1, forKey: versionKey)
            await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
        } catch {
            AppLogger.error("Watch history dedup failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Voids the result of a cloud-sync bug that logged a movie-shaped `WatchEvent`
    /// (`episodeID == nil`) for a completed TV show. It wrote the show's cumulative
    /// `cachedRuntime` onto the completion date — e.g. Abbott Elementary's 2,183
    /// minutes showed as 36+ hours of watch time in one day in Year in Review.
    ///
    /// Voiding, not deleting: the ledger row is excluded from derived stats, and the
    /// void is pushed to the cloud on the next sync. Deleting would let the remote
    /// copy be pulled back. Episode-level events and real movie events are untouched.
    static func runImportedMovieEventRepairIfNeeded(container: ModelContainer) async {
        let versionKey = UserDefaultsKeys.importedMovieEventRepairV1.rawValue
        guard UserDefaults.standard.integer(forKey: versionKey) < 1 else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "importedMovieEventRepair", container: container) {
                let context = ModelContext(container)
                let items = try context.fetch(FetchDescriptor<MediaItem>())
                let tvShowIDs = Set(items.filter { $0.type == .tvShow }.map(\.id))
                guard !tvShowIDs.isEmpty else { return }

                let events = try context.fetch(FetchDescriptor<WatchEvent>())
                let now = Date()
                var voided = 0
                for event in events where event.isActive {
                    guard event.episodeID == nil, tvShowIDs.contains(event.mediaID) else { continue }
                    event.voidedAt = now
                    voided += 1
                }
                if voided > 0 {
                    try context.save()
                    AppLogger.info("🧹 Voided \(voided) movie-shaped events on TV shows", logger: AppLogger.background)
                }
            }
            guard didRun else { return }
            UserDefaults.standard.set(1, forKey: versionKey)
            await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
        } catch {
            AppLogger.error("Imported movie event repair failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    static func runWatchHistoryRepairIfNeeded(container: ModelContainer) async {
        let versionKey = UserDefaultsKeys.watchHistoryRepairV1.rawValue
        guard UserDefaults.standard.integer(forKey: versionKey) < 1 else { return }

        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "watchHistoryRepair", container: container) {
                let context = ModelContext(container)
                let items = try context.fetch(FetchDescriptor<MediaItem>())
                let validMediaIDs = Set(items.map(\.id))
                let cycles = try context.fetch(FetchDescriptor<WatchCycle>())
                let events = try context.fetch(FetchDescriptor<WatchEvent>())
                let cycleByID = Dictionary(uniqueKeysWithValues: cycles.map { ($0.id, $0) })
                var activeEventKeys = Set<String>()
                for event in events {
                    guard validMediaIDs.contains(event.mediaID),
                          cycleByID[event.cycleID]?.mediaID == event.mediaID else {
                        context.delete(event)
                        continue
                    }
                    guard event.isActive else { continue }
                    let key = "\(event.cycleID.uuidString)|\(event.episodeID ?? "movie")"
                    if !activeEventKeys.insert(key).inserted {
                        context.delete(event)
                    }
                }
                for cycle in cycles {
                    if cycle.stateRaw == WatchCycleState.completed.rawValue {
                        cycle.isComplete = true
                    }
                    if !validMediaIDs.contains(cycle.mediaID) {
                        context.delete(cycle)
                    }
                }
                try context.save()
            }
            guard didRun else { return }
            UserDefaults.standard.set(1, forKey: versionKey)
            await MainActor.run { MediaStateService.shared.postMediaStateChanged() }
        } catch {
            AppLogger.error("Watch history repair failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Prunes CoreData/SwiftData internal change tracking tables (`ACHANGE`, `ATRANSACTION`)
    /// older than 14 days and cleans up stale transaction metadata.
    /// Runs weekly in the background to prevent unbounded growth of change logs.
    static func prunePersistentHistoryIfNeeded(container: ModelContainer) async {
        let lastPruneKey = "lastPersistentHistoryPruneTimestamp"
        let lastPrune = UserDefaults.standard.double(forKey: lastPruneKey)
        let now = Date().timeIntervalSince1970
        // Throttle to once every 7 days (TimeInterval.days7)
        guard now - lastPrune > TimeInterval.days7 else { return }

        let succeeded = OSAllocatedUnfairLock<Bool>(uncheckedState: false)
        do {
            let didRun = try await BackgroundOperationGate.shared.performHealIfIdle(label: "prunePersistentHistory", container: container) {
                // Use the store URL to execute SQLite deletion directly on CoreData's history tracking tables.
                // ACHANGE and ATRANSACTION are system tables not exposed via SwiftData models.
                guard let storeURL = maintenanceStoreURL(),
                      FileManager.default.fileExists(atPath: storeURL.path),
                      let db = openMaintenanceDatabase(at: storeURL) else { return }
                defer { sqlite3_close(db) }

                // Cutoff: CoreData timestamp (seconds since 2001-01-01) for 14 days ago
                let cutoffCoreData = (Date().timeIntervalSince1970 - TimeInterval.days7 * 2) - 978307200.0
                let ok = withMaintenanceTransaction(db, label: "prunePersistentHistory") {
                    let deletedChanges = executeMaintenanceStatement(
                        db,
                        sql: """
                        DELETE FROM ACHANGE
                        WHERE ZTRANSACTIONID IN (
                            SELECT Z_PK FROM ATRANSACTION WHERE ZTIMESTAMP < ?
                        );
                        """,
                        bind: { sqlite3_bind_double($0, 1, cutoffCoreData) }
                    )
                    let deletedTransactions = executeMaintenanceStatement(
                        db,
                        sql: "DELETE FROM ATRANSACTION WHERE ZTIMESTAMP < ?;",
                        bind: { sqlite3_bind_double($0, 1, cutoffCoreData) }
                    )
                    // Clean orphaned transaction strings if table exists
                    let deletedStrings = executeMaintenanceStatement(
                        db,
                        sql: """
                        DELETE FROM ATRANSACTIONSTRING
                        WHERE Z_PK NOT IN (
                            SELECT DISTINCT ZPROCESSID FROM ATRANSACTION WHERE ZPROCESSID IS NOT NULL
                            UNION
                            SELECT DISTINCT ZCONTEXTNAME FROM ATRANSACTION WHERE ZCONTEXTNAME IS NOT NULL
                            UNION
                            SELECT DISTINCT ZAUTHOR FROM ATRANSACTION WHERE ZAUTHOR IS NOT NULL
                        );
                        """
                    )
                    // Drop legacy scratch debug table if lingering from past imports/scripts
                    let droppedScratch = executeMaintenanceExec(db, sql: "DROP TABLE IF EXISTS \"log\";")
                    return deletedChanges && deletedTransactions && deletedStrings && droppedScratch
                }
                guard ok else { return }

                // Checkpoint WAL so changes merge back into primary database file
                sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
                AppLogger.info("🧹 Cleaned CoreData persistent history older than 14 days", logger: AppLogger.background)
                succeeded.withLock { $0 = true }
            }

            if didRun, succeeded.withLock({ $0 }) {
                UserDefaults.standard.set(now, forKey: lastPruneKey)
            }
        } catch {
            AppLogger.error("Persistent history pruning failed: \(error.localizedDescription)", logger: AppLogger.background)
        }
    }

    /// Prunes excess season cast members beyond rank 12 per show season.
    /// Reduces season cast from ~69k rows to ~10k rows, reclaiming ~10MB disk and ~35MB RAM.
    static func pruneSeasonCastToTop12IfNeeded(container: ModelContainer) async {
        let migrationKey = "prunedSeasonCastToTop12"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        guard let storeURL = maintenanceStoreURL(),
              FileManager.default.fileExists(atPath: storeURL.path),
              let db = openMaintenanceDatabase(at: storeURL) else { return }
        defer { sqlite3_close(db) }

        let pruneSQL = """
        WITH RankedCast AS (
            SELECT Z_PK,
                   ROW_NUMBER() OVER (PARTITION BY ZSHOWID, ZSEASONNUMBER ORDER BY ZORDER ASC) as rank
            FROM ZSEASONCASTMEMBER
        )
        DELETE FROM ZSEASONCASTMEMBER
        WHERE Z_PK IN (
            SELECT Z_PK FROM RankedCast WHERE rank > 12
        );
        """

        // Sync denormalized counts on TVSeason
        let syncCountsSQL = """
        UPDATE ZTVSEASON
        SET ZSEASONCASTCOUNT = (
            SELECT COUNT(*) FROM ZSEASONCASTMEMBER WHERE ZSEASONCASTMEMBER.ZSEASON = ZTVSEASON.Z_PK
        );
        """

        let ok = withMaintenanceTransaction(db, label: "pruneSeasonCastToTop12") {
            executeMaintenanceStatement(db, sql: pruneSQL)
                && executeMaintenanceStatement(db, sql: syncCountsSQL)
        }
        guard ok else { return }

        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        AppLogger.info("🧹 Pruned excess season cast members to top 12 per season", logger: AppLogger.background)
        UserDefaults.standard.set(true, forKey: migrationKey)

        await MainActor.run {
            TasteActor.clearCache()
            ScopedStatsActor.invalidateCache()
        }
    }

    /// Prunes series-level and movie CastMember rows beyond rank 15 per title.
    /// Halves ZCASTMEMBER table storage and speeds up CastSectionView.
    static func pruneCastMembersToTop15IfNeeded(container: ModelContainer) async {
        let migrationKey = "prunedCastMembersToTop15"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        guard let storeURL = maintenanceStoreURL(),
              FileManager.default.fileExists(atPath: storeURL.path),
              let db = openMaintenanceDatabase(at: storeURL) else { return }
        defer { sqlite3_close(db) }

        let pruneSQL = """
        WITH RankedCast AS (
            SELECT Z_PK,
                   ROW_NUMBER() OVER (
                       PARTITION BY COALESCE(ZMOVIEDETAILS, ZTVSHOWDETAILS, ZMEDIAID)
                       ORDER BY ZORDER ASC
                   ) as rank
            FROM ZCASTMEMBER
        )
        DELETE FROM ZCASTMEMBER
        WHERE Z_PK IN (
            SELECT Z_PK FROM RankedCast WHERE rank > 15
        );
        """

        let ok = withMaintenanceTransaction(db, label: "pruneCastMembersToTop15") {
            executeMaintenanceStatement(db, sql: pruneSQL)
        }
        guard ok else { return }

        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        AppLogger.info("🧹 Pruned series and movie cast members to top 15 per title", logger: AppLogger.background)
        UserDefaults.standard.set(true, forKey: migrationKey)
    }

    /// Reclaims freelist pages and defragments SQLite storage once a month when idle.
    static func vacuumDatabaseIfNeeded(container: ModelContainer) async {
        let lastVacuumKey = "lastDatabaseVacuumTimestamp"
        let lastVacuum = UserDefaults.standard.double(forKey: lastVacuumKey)
        let now = Date().timeIntervalSince1970
        guard now - lastVacuum >= TimeInterval.days30 else { return }

        guard let storeURL = maintenanceStoreURL(),
              FileManager.default.fileExists(atPath: storeURL.path),
              let db = openMaintenanceDatabase(at: storeURL) else { return }
        defer { sqlite3_close(db) }

        // VACUUM shrinks the SQLite database on disk by defragmenting and removing unallocated pages
        if executeMaintenanceExec(db, sql: "VACUUM;") {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
            AppLogger.info("🗜️ Defragmented and vacuumed database successfully", logger: AppLogger.background)
            UserDefaults.standard.set(now, forKey: lastVacuumKey)
        }
    }

    /// Prunes search cache entries older than 7 days directly via SQLite.
    static func pruneStaleSearchCacheIfNeeded(container: ModelContainer) async {
        guard let storeURL = maintenanceStoreURL(),
              FileManager.default.fileExists(atPath: storeURL.path),
              let db = openMaintenanceDatabase(at: storeURL) else { return }
        defer { sqlite3_close(db) }

        // 7 days cutoff in CoreData epoch
        let cutoffCoreData = (Date().timeIntervalSince1970 - TimeInterval.days7) - 978307200.0
        let pruneSQL = "DELETE FROM ZSEARCHCACHEENTITY WHERE ZTIMESTAMP < ?;"
        let ok = withMaintenanceTransaction(db, label: "pruneStaleSearchCache") {
            executeMaintenanceStatement(db, sql: pruneSQL) {
                sqlite3_bind_double($0, 1, cutoffCoreData)
            }
        }
        guard ok else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        AppLogger.info("🧹 Cleaned stale search cache older than 7 days", logger: AppLogger.background)
    }

    // MARK: - Live-store SQLite maintenance helpers

    /// How long a maintenance write waits for a busy CoreData connection before
    /// giving up. Without this, a transient lock read as a failed migration.
    private static let maintenanceBusyTimeoutMilliseconds: Int32 = 5_000

    /// The live store URL used by maintenance tasks. Previews run against the
    /// dev bundle's directory, matching the previous launch-path behavior.
    private static func maintenanceStoreURL() -> URL? {
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        let directoryName = (StoreLocation.isDevBundle || isPreview)
            ? StoreLocation.devDirectoryName
            : StoreLocation.productionDirectoryName
        return try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        .appendingPathComponent(directoryName)
        .appendingPathComponent(StoreLocation.storeFilename)
    }

    /// Opens the SQLite file for a maintenance write and installs a busy timeout.
    private static func openMaintenanceDatabase(at url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let db else {
            if let db {
                let message = String(cString: sqlite3_errmsg(db))
                AppLogger.warning(
                    "Maintenance could not open store: \(message)",
                    logger: AppLogger.background
                )
                sqlite3_close(db)
            } else {
                AppLogger.warning("Maintenance could not open store (sqlite \(rc))", logger: AppLogger.background)
            }
            return nil
        }
        sqlite3_busy_timeout(db, maintenanceBusyTimeoutMilliseconds)
        return db
    }

    /// Runs a DML statement, checking prepare/bind/step so a locked or failed write
    /// is reported instead of being treated as a completed migration.
    private static func executeMaintenanceStatement(
        _ db: OpaquePointer,
        sql: String,
        bind: (OpaquePointer) -> Int32 = { _ in SQLITE_OK }
    ) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            let message = String(cString: sqlite3_errmsg(db))
            AppLogger.warning(
                "Maintenance prepare failed: \(message)",
                logger: AppLogger.background
            )
            return false
        }
        defer { sqlite3_finalize(statement) }
        guard bind(statement) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            AppLogger.warning(
                "Maintenance bind failed: \(message)",
                logger: AppLogger.background
            )
            return false
        }
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE else {
            let message = String(cString: sqlite3_errmsg(db))
            AppLogger.warning(
                "Maintenance statement failed (\(rc)): \(message)",
                logger: AppLogger.background
            )
            return false
        }
        return true
    }

    /// Runs a raw SQLite command, logging and freeing any error message.
    @discardableResult
    private static func executeMaintenanceExec(_ db: OpaquePointer, sql: String) -> Bool {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if let errorMessage {
            let message = String(cString: errorMessage)
            sqlite3_free(errorMessage)
            if rc != SQLITE_OK {
                AppLogger.warning(
                    "Maintenance SQL failed: \(message)",
                    logger: AppLogger.background
                )
            }
        }
        return rc == SQLITE_OK
    }

    /// Executes `body` inside `BEGIN IMMEDIATE` and commits only when every statement
    /// succeeded. A failed or interrupted pass rolls back and leaves its done-flag unset
    /// so the next launch can retry instead of permanently skipping the migration.
    private static func withMaintenanceTransaction(
        _ db: OpaquePointer,
        label: String,
        _ body: () -> Bool
    ) -> Bool {
        guard executeMaintenanceExec(db, sql: "BEGIN IMMEDIATE;") else { return false }
        if body(), executeMaintenanceExec(db, sql: "COMMIT;") {
            return true
        }
        _ = executeMaintenanceExec(db, sql: "ROLLBACK;")
        AppLogger.warning("Maintenance transaction rolled back: \(label)", logger: AppLogger.background)
        return false
    }
}
