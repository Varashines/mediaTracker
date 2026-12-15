import Foundation
import SwiftData

// Library import — restore from backup files. Extension of the shared
// BackgroundDataService actor (split from it; see that file for orchestration).


enum ImportConflictStrategy: String, CaseIterable, Identifiable, Sendable {
    case merge = "Merge"
    case overwrite = "Overwrite"
    case skip = "Skip"

    var id: String { rawValue }

    var title: String { rawValue }

    var description: String {
        switch self {
        case .merge: return "Keep existing items, fill in missing fields from backup"
        case .overwrite: return "Replace existing matching items with backup version"
        case .skip: return "Only add new items, preserve existing items untouched"
        }
    }
}

struct ImportProgress: Sendable {
    let processedCount: Int
    let totalCount: Int
    let importedCount: Int
    let mergedCount: Int
    let skippedCount: Int
    let currentTitle: String
    let isCancelled: Bool
    let isFinished: Bool
}

private struct LibraryImportBatchResult {
    let imported: Int
    let merged: Int
    let skipped: Int
    let itemsNeedingBackfill: [String]
    let failure: (any Error)?

    var tuple: (imported: Int, merged: Int, skipped: Int, itemsNeedingBackfill: [String]) {
        (imported, merged, skipped, itemsNeedingBackfill)
    }
}

extension BackgroundDataService {
    func importLibraryData(
        backup: LibraryBackup,
        strategy: ImportConflictStrategy = .skip,
        triggerPostImportBackfill: Bool = true,
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async -> (imported: Int, merged: Int, skipped: Int, itemsNeedingBackfill: [String]) {
        let result = await importLibraryItems(
            totalCount: backup.items.count,
            strategy: strategy,
            triggerPostImportBackfill: triggerPostImportBackfill,
            onProgress: onProgress
        ) { processItem in
            for itemData in backup.items {
                try processItem(itemData)
            }
        }
        // An in-memory array has no decoding failures; cancellation is handled
        // by the shared importer and returned as partial counts.
        if let failure = result.failure {
            AppLogger.warning("In-memory library import failed: \(failure)", logger: AppLogger.sync)
        }
        if backup.version <= LibraryBackup.currentVersion {
            applyWatchHistory(
                cycles: backup.watchCycles ?? [],
                events: backup.watchEvents ?? [],
                strategy: strategy
            )
        }
        return result.tuple
    }

    /// Streams a validated backup directly into SwiftData. No `[MediaItemData]`
    /// is built, and the actor retains the ModelContainer for the whole restore.
    func importLibraryData(
        source: LibraryBackupSource,
        strategy: ImportConflictStrategy = .skip,
        triggerPostImportBackfill: Bool = true,
        onProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) async throws -> (imported: Int, merged: Int, skipped: Int, itemsNeedingBackfill: [String]) {
        let result = await importLibraryItems(
            totalCount: source.itemCount,
            strategy: strategy,
            triggerPostImportBackfill: triggerPostImportBackfill,
            onProgress: onProgress
        ) { processItem in
            try source.forEachItem(processItem)
        }
        if let failure = result.failure { throw failure }

        var cycles: [WatchCycleBackupData] = []
        try source.forEachWatchCycle { cycles.append($0) }
        var events: [WatchEventBackupData] = []
        try source.forEachWatchEvent { events.append($0) }
        applyWatchHistory(cycles: cycles, events: events, strategy: strategy)

        return result.tuple
    }

    /// Restores the watch ledger from a backup. History for titles that are not
    /// present locally is skipped, and events whose cycle is missing are dropped,
    /// so a restore can never create orphans.
    @discardableResult
    private func applyWatchHistory(
        cycles: [WatchCycleBackupData],
        events: [WatchEventBackupData],
        strategy: ImportConflictStrategy
    ) -> Int {
        guard !cycles.isEmpty || !events.isEmpty else { return 0 }

        var itemDescriptor = FetchDescriptor<MediaItem>()
        itemDescriptor.propertiesToFetch = [\.id]
        let localMediaIDs = Set((try? modelContext.fetch(itemDescriptor))?.map(\.id) ?? [])

        let existingCycles = Dictionary(
            ((try? modelContext.fetch(FetchDescriptor<WatchCycle>())) ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var knownCycleIDs = Set(existingCycles.keys)
        var inserted = 0
        var modified = 0

        for record in cycles where localMediaIDs.contains(record.mediaID) {
            if let existing = existingCycles[record.id] {
                if strategy == .overwrite {
                    existing.stateRaw = record.stateRaw
                    existing.stateChangedAt = record.stateChangedAt
                    existing.completedAt = record.completedAt
                    existing.isComplete = record.isComplete
                    existing.isRewatch = record.isRewatch
                    existing.isBackfilled = record.isBackfilled
                    // A backup is authoritative under .overwrite, including a deliberately
                    // empty scope. The old non-empty guard made a cleared scope unrestorable.
                    existing.scopeEpisodeIDs = record.scopeEpisodeIDs
                    modified += 1
                }
                continue
            }
            let cycle = WatchCycle(
                id: record.id,
                mediaID: record.mediaID,
                kind: WatchCycleKind(rawValue: record.kindRaw) ?? .movie,
                startedAt: record.startedAt,
                completedAt: record.completedAt,
                state: WatchCycleState(rawValue: record.stateRaw) ?? .active,
                isBackfilled: record.isBackfilled,
                isRewatch: record.isRewatch,
                isComplete: record.isComplete,
                scopeEpisodeIDs: record.scopeEpisodeIDs,
                stateChangedAt: record.stateChangedAt
            )
            modelContext.insert(cycle)
            knownCycleIDs.insert(record.id)
            inserted += 1
        }

        let eventDescriptor = FetchDescriptor<WatchEvent>()
        let existingEvents = Dictionary(
            ((try? modelContext.fetch(eventDescriptor)) ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for record in events where localMediaIDs.contains(record.mediaID) {
            guard let cycleID = record.cycleID, knownCycleIDs.contains(cycleID) else { continue }
            if let existing = existingEvents[record.id] {
                guard strategy == .overwrite else { continue }
                // Events are immutable during normal use, but a backup may carry a
                // later void (`voidedAt`) or correction. Under .overwrite the backup
                // version must win, just as it does for cycles and media items.
                existing.cycleID = cycleID
                existing.mediaID = record.mediaID
                existing.episodeID = record.episodeID
                existing.watchedAt = record.watchedAt
                existing.sourceRaw = record.sourceRaw
                existing.timezoneIdentifier = record.timezoneIdentifier
                existing.runtimeMinutes = record.runtimeMinutes
                existing.voidedAt = record.voidedAt
                existing.deduplicationKey = record.deduplicationKey
                existing.isBackfilled = record.isBackfilled
                modified += 1
                continue
            }
            let event = WatchEvent(
                id: record.id,
                cycleID: cycleID,
                mediaID: record.mediaID,
                episodeID: record.episodeID,
                watchedAt: record.watchedAt,
                source: WatchEventSource(rawValue: record.sourceRaw) ?? .imported,
                timezoneIdentifier: record.timezoneIdentifier,
                runtimeMinutes: record.runtimeMinutes,
                voidedAt: record.voidedAt,
                deduplicationKey: record.deduplicationKey,
                isBackfilled: record.isBackfilled
            )
            modelContext.insert(event)
            inserted += 1
        }

        if inserted > 0 || modified > 0 {
            modelContext.saveReportingFailure()
            MediaStateService.notifyLedgerChanged()
            AppLogger.info("Restored \(inserted) and updated \(modified) watch-ledger row(s) from backup", logger: AppLogger.sync)
        }
        return inserted
    }

    private func importLibraryItems(
        totalCount: Int,
        strategy: ImportConflictStrategy,
        triggerPostImportBackfill: Bool,
        onProgress: (@Sendable (ImportProgress) -> Void)?,
        readItems: (_ processItem: (MediaItemData) throws -> Void) throws -> Void
    ) async -> LibraryImportBatchResult {
        let context = modelContext
        var descriptor = FetchDescriptor<MediaItem>()
        descriptor.propertiesToFetch = [\.id, \.typeValue]
        let existingItems = (try? context.fetch(descriptor)) ?? []
        let existingMap = Dictionary(
            uniqueKeysWithValues: existingItems.map {
                (MediaItemData.importKey(id: $0.id, typeRawValue: $0.type?.rawValue ?? ""), $0)
            }
        )

        // Batched lookups replace per-season/per-episode FetchDescriptor calls (N+1).
        let seasonFetch = FetchDescriptor<TVSeason>()
        var existingSeasonsByUniqueID: [String: TVSeason] = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(seasonFetch)) ?? []).compactMap { season in
                season.uniqueID.map { ($0, season) }
            }
        )
        let episodeFetch = FetchDescriptor<TVEpisode>()
        var existingEpisodesByUniqueID: [String: TVEpisode] = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(episodeFetch)) ?? []).compactMap { episode in
                episode.uniqueID.map { ($0, episode) }
            }
        )

        var importedCount = 0
        var mergedCount = 0
        var skippedCount = 0
        var processedCount = 0
        var itemsNeedingBackfill: [String] = []
        var currentTitle = ""

        func processItem(_ itemData: MediaItemData) throws {
            currentTitle = itemData.title
            try Task.checkCancellation()

            let mediaType = MediaItemData.canonicalMediaType(for: itemData.type, id: itemData.id)
            let uniqueID = MediaItemData.canonicalID(itemData.id, type: mediaType)
            let tmdbIDPart = uniqueID.split(separator: "_").last ?? uniqueID[...]
            let key = MediaItemData.importKey(id: uniqueID, typeRawValue: mediaType.rawValue)
            let watchedDates = itemData.watchedEpisodeDates ?? [:]

            if let existing = existingMap[key] {
                let hasDetails = (existing.type == .movie && existing.movieDetails != nil)
                    || (existing.type == .tvShow && existing.tvShowDetails != nil && !existing.cachedGenres.isEmpty)
                switch strategy {
                case .skip:
                    skippedCount += 1
                case .merge:
                    if existing.tasteValue == TasteValue.none.rawValue, let newTaste = itemData.taste {
                        existing.tasteValue = TasteValue.canonicalRaw(newTaste)
                    }
                    if itemData.dateAdded < (existing.dateAdded ?? .distantFuture) {
                        existing.dateAdded = itemData.dateAdded
                    }
                    if let backupDate = itemData.lastInteractionDate,
                       backupDate > (existing.lastInteractionDate ?? .distantPast) {
                        existing.lastInteractionDate = backupDate
                    }
                    if let backupStateDate = itemData.lastStateChangeDate {
                        existing.lastStateChangeDate = backupStateDate
                    }
                    itemData.applyMetadata(to: existing, preserveLastUpdated: hasDetails)
                    if !hasDetails { itemsNeedingBackfill.append(existing.id) }
                    // Restore watch state BEFORE the recount, so progress is computed
                    // from the backup rather than from an empty episode list.
                    restoreImportedEpisodeProgress(
                        for: existing,
                        itemData: itemData,
                        tmdbIDPart: tmdbIDPart,
                        uniqueID: uniqueID,
                        watchedDates: watchedDates,
                        context: context,
                        existingSeasonsByUniqueID: &existingSeasonsByUniqueID,
                        existingEpisodesByUniqueID: &existingEpisodesByUniqueID
                    )
                    existing.syncCachedProperties(dirty: .all)
                    mergedCount += 1
                case .overwrite:
                    existing.state = MediaState(rawValue: itemData.state) ?? .wishlist
                    if let backupStateDate = itemData.lastStateChangeDate {
                        existing.lastStateChangeDate = backupStateDate
                    }
                    existing.dateAdded = itemData.dateAdded
                    existing.tasteValue = TasteValue.canonicalRaw(itemData.taste)
                    existing.lastInteractionDate = itemData.lastInteractionDate ?? existing.lastInteractionDate
                    itemData.applyMetadata(to: existing, preserveLastUpdated: hasDetails)
                    if !hasDetails { itemsNeedingBackfill.append(existing.id) }
                    // Same ordering as `.merge`: restore, then recount.
                    restoreImportedEpisodeProgress(
                        for: existing,
                        itemData: itemData,
                        tmdbIDPart: tmdbIDPart,
                        uniqueID: uniqueID,
                        watchedDates: watchedDates,
                        context: context,
                        existingSeasonsByUniqueID: &existingSeasonsByUniqueID,
                        existingEpisodesByUniqueID: &existingEpisodesByUniqueID
                    )
                    existing.syncCachedProperties(dirty: .all)
                    if mediaType == .movie,
                       itemData.state == MediaState.completedRaw {
                        let watchedAt = itemData.lastStateChangeDate ?? itemData.dateAdded
                        WatchHistoryCoordinator.recordImportedMovie(
                            mediaID: existing.id,
                            watchedAt: watchedAt,
                            runtimeMinutes: existing.cachedRuntime,
                            context: context
                        )
                    }
                    mergedCount += 1
                }
                if strategy != .skip {
                    itemData.applySeasonTasteOverrides(to: existing, in: context, mergeOnlyIfEmpty: strategy == .merge)
                }
            } else {
                let item = MediaItem(
                    id: uniqueID,
                    title: itemData.title,
                    overview: "",
                    posterURL: nil,
                    releaseDate: nil,
                    type: mediaType
                )
                item.state = MediaState(rawValue: itemData.state) ?? .wishlist
                if let backupStateDate = itemData.lastStateChangeDate {
                    item.lastStateChangeDate = backupStateDate
                }
                item.dateAdded = itemData.dateAdded
                item.tasteValue = TasteValue.canonicalRaw(itemData.taste)
                item.lastInteractionDate = itemData.lastInteractionDate
                itemData.applyMetadata(to: item, preserveLastUpdated: false)
                itemsNeedingBackfill.append(uniqueID)
                item.syncCachedProperties(dirty: .all)
                context.insert(item)
                if mediaType == .movie,
                   itemData.state == MediaState.completedRaw {
                    let watchedAt = itemData.lastStateChangeDate ?? itemData.dateAdded
                    WatchHistoryCoordinator.recordImportedMovie(
                        mediaID: item.id,
                        watchedAt: watchedAt,
                        runtimeMinutes: item.cachedRuntime,
                        context: context
                    )
                }
                importedCount += 1

                itemData.applySeasonTasteOverrides(to: item, in: context)

                // Restore Episode Progress
                restoreImportedEpisodeProgress(
                    for: item,
                    itemData: itemData,
                    tmdbIDPart: tmdbIDPart,
                    uniqueID: uniqueID,
                    watchedDates: watchedDates,
                    context: context,
                    existingSeasonsByUniqueID: &existingSeasonsByUniqueID,
                    existingEpisodesByUniqueID: &existingEpisodesByUniqueID
                )
            }
            
            processedCount += 1
            if processedCount % 25 == 0 || processedCount == totalCount {
                // Intentional batch save inside import loop — SaveCoordinator's
                // 350ms debounce would coalesce 25-item checkpoints into one
                // late save and lose progress granularity / crash-safety.
                do { try context.save() } catch {
                    AppLogger.warning("Import intermediate save failed: \(error)", logger: AppLogger.sync)
                }
                onProgress?(ImportProgress(
                    processedCount: processedCount,
                    totalCount: totalCount,
                    importedCount: importedCount,
                    mergedCount: mergedCount,
                    skippedCount: skippedCount,
                    currentTitle: itemData.title,
                    isCancelled: false,
                    isFinished: processedCount == totalCount
                ))
            }
        }

        do {
            try readItems(processItem)
        } catch is CancellationError {
            onProgress?(ImportProgress(
                processedCount: processedCount,
                totalCount: totalCount,
                importedCount: importedCount,
                mergedCount: mergedCount,
                skippedCount: skippedCount,
                currentTitle: currentTitle,
                isCancelled: true,
                isFinished: false
            ))
            return LibraryImportBatchResult(
                imported: importedCount,
                merged: mergedCount,
                skipped: skippedCount,
                itemsNeedingBackfill: itemsNeedingBackfill,
                failure: nil
            )
        } catch {
            return LibraryImportBatchResult(
                imported: importedCount,
                merged: mergedCount,
                skipped: skippedCount,
                itemsNeedingBackfill: itemsNeedingBackfill,
                failure: error
            )
        }

        // Intentional final batch save — import must be durable before backfill Tasks.
        do { try context.save() } catch {
            AppLogger.warning("Import final save failed: \(error)", logger: AppLogger.sync)
        }

        // Post-import comprehensive backfill for genres, cast/directors, episode data and air dates
        if triggerPostImportBackfill && (importedCount > 0 || mergedCount > 0) {
            let idsToBackfill = itemsNeedingBackfill
            Task.detached(priority: .background) {
                await BackgroundTaskManager.shared.backfillMissingLibraryMetadata(priorityIDs: idsToBackfill)
                await BackgroundTaskManager.shared.refreshMissingAirDates(cap: 50)
                await BackgroundTaskManager.shared.refreshStalePremiereBadges()
            }
        }
        onProgress?(ImportProgress(
            processedCount: totalCount,
            totalCount: totalCount,
            importedCount: importedCount,
            mergedCount: mergedCount,
            skippedCount: skippedCount,
            currentTitle: "",
            isCancelled: false,
            isFinished: true
        ))
        return LibraryImportBatchResult(
            imported: importedCount,
            merged: mergedCount,
            skipped: skippedCount,
            itemsNeedingBackfill: itemsNeedingBackfill,
            failure: nil
        )
    }

    /// Restores per-episode watch state from a backup onto `item`.
    ///
    /// Both branches of the import need this. The existing-item branch used to skip
    /// it entirely and then call `syncCachedProperties`, which recomputed the show as
    /// 0% watched — and auto-advance then rewrote a backed-up "Completed" title to
    /// Wishlist. Re-importing a backup over an existing library silently destroyed it.
    private func restoreImportedEpisodeProgress(
        for item: MediaItem,
        itemData: MediaItemData,
        tmdbIDPart: Substring,
        uniqueID: String,
        watchedDates: [String: Date],
        context: ModelContext,
        existingSeasonsByUniqueID: inout [String: TVSeason],
        existingEpisodesByUniqueID: inout [String: TVEpisode]
    ) {
        guard item.type == .tvShow,
              let watchedIDs = itemData.watchedEpisodeIDs,
              let tmdbID = Int(tmdbIDPart)
        else { return }

        var seasonEpisodes: [Int: Set<Int>] = [:]
        for epID in watchedIDs {
            let parts = epID.split(separator: "_")
            if parts.count == 3,
               let sNum = Int(parts[1]),
               let eNum = Int(parts[2]) {
                seasonEpisodes[sNum, default: []].insert(eNum)
            }
        }

        for (sNum, watchedNumbers) in seasonEpisodes {
            let seasonUniqueID = "\(tmdbID)_\(sNum)"
            let season = existingSeasonsByUniqueID[seasonUniqueID] ?? {
                let newSeason = TVSeason(seasonNumber: sNum, name: "Season \(sNum)", episodeCount: 0, airDate: nil)
                newSeason.uniqueID = seasonUniqueID
                newSeason.showID = tmdbID
                newSeason.tvShowDetails = nil
                context.insert(newSeason)
                existingSeasonsByUniqueID[seasonUniqueID] = newSeason
                return newSeason
            }()

            for eNum in watchedNumbers {
                let epUniqueID = "\(tmdbID)_\(sNum)_\(eNum)"
                if let existing = existingEpisodesByUniqueID[epUniqueID], existing.modelContext != nil {
                    let wasWatched = existing.isWatched
                    let watchedAt = watchedDates[epUniqueID]
                    existing.applyImportedWatchState(watchedAt: watchedAt)
                    // Mint a ledger event only for the transition. Re-importing the
                    // same backup over an existing library must not duplicate watch
                    // history — that would inflate year-in-review and stats.
                    guard !wasWatched else { continue }
                    let eventDate = watchedAt ?? existing.watchedDate ?? existing.lastWatchedDate ?? item.dateAdded ?? Date()
                    WatchHistoryCoordinator.recordImportedEpisode(
                        mediaID: uniqueID,
                        episodeID: epUniqueID,
                        watchedAt: eventDate,
                        runtimeMinutes: existing.runtime,
                        context: context
                    )
                    continue
                }
                let episode = TVEpisode(
                    episodeNumber: eNum, seasonNumber: sNum,
                    name: "Episode \(eNum)", overview: "",
                    airDate: nil, runtime: nil,
                    isWatched: true, showID: tmdbID
                )
                episode.uniqueID = epUniqueID
                episode.season = season
                let watchedAt = watchedDates[epUniqueID] ?? item.dateAdded ?? Date()
                episode.applyImportedWatchState(watchedAt: watchedAt)
                context.insert(episode)
                existingEpisodesByUniqueID[epUniqueID] = episode
                WatchHistoryCoordinator.recordImportedEpisode(
                    mediaID: uniqueID,
                    episodeID: epUniqueID,
                    watchedAt: watchedAt,
                    runtimeMinutes: episode.runtime,
                    context: context
                )
            }
        }
    }

    func importCollections(backup: LibraryBackup) async {
        guard let collectionData = backup.collections, !collectionData.isEmpty else { return }
        do {
            try await importCollections { processCollection in
                for collection in collectionData {
                    processCollection(collection)
                }
            }
        } catch {
            AppLogger.warning("In-memory collection import failed: \(error)", logger: AppLogger.sync)
        }
    }

    func importCollections(source: LibraryBackupSource) async throws {
        guard source.collectionCount > 0 else { return }
        try await importCollections { processCollection in
            try source.forEachCollection { collection in
                try Task.checkCancellation()
                processCollection(collection)
            }
        }
    }

    private func importCollections(
        readCollections: (_ processCollection: (CollectionBackupData) -> Void) throws -> Void
    ) async throws {
        let context = modelContext
        let existingDescriptor = FetchDescriptor<MediaCollection>()
        let existingCollections = (try? context.fetch(existingDescriptor)) ?? []
        var existingIDs = Set(existingCollections.map { $0.id })
        var importedCount = 0

        try readCollections { colData in
            guard restoreCollection(
                colData,
                context: context,
                existingIDs: &existingIDs
            ) else { return }
            importedCount += 1
        }

        if importedCount > 0 {
            // Intentional batch save — collection restore is a bulk write off the UI frame.
            context.saveReportingFailure()
            await MainActor.run {
                AppLogger.info("📦 Restored \(importedCount) collections from backup.", logger: AppLogger.data)
            }
        }
    }

    @discardableResult
    private func restoreCollection(
        _ colData: CollectionBackupData,
        context: ModelContext,
        existingIDs: inout Set<UUID>
    ) -> Bool {
        guard !existingIDs.contains(colData.id) else { return false }

        let collection = MediaCollection(name: colData.name, systemImage: colData.systemImage, isSmart: colData.smartRulesData != nil)
        collection.id = colData.id
        collection.notes = colData.notes
        collection.isPinned = colData.isPinned
        collection.completedItemIDs = colData.completedItemIDs
        collection.smartRulesData = colData.smartRulesData
        context.insert(collection)
        existingIDs.insert(colData.id)

        if colData.smartRulesData == nil, let itemIDs = colData.itemIDs, !itemIDs.isEmpty {
            let idSet = Set(itemIDs)
            let batchDescriptor = FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { idSet.contains($0.id) })
            let fetchedItems = (try? context.fetch(batchDescriptor)) ?? []
            let itemsByID = Dictionary<String, MediaItem>(uniqueKeysWithValues: fetchedItems.map { ($0.id, $0) })
            for itemID in itemIDs {
                if let item = itemsByID[itemID], item.modelContext != nil {
                    collection.items.append(item)
                }
            }
        }
        return true
    }

}
