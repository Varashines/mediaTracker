import Foundation
import SwiftData

// MARK: - Apply / reconcile
extension CloudSyncService {
    func preloadMedia(ids: Set<String>) throws -> [String: MediaItem] {
        var byID: [String: MediaItem] = [:]
        let allIDs = Array(ids)
        let chunkSize = 500
        for start in stride(from: 0, to: allIDs.count, by: chunkSize) {
            let slice = Array(allIDs[start..<min(start + chunkSize, allIDs.count)])
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { slice.contains($0.id) })
            for item in try modelContext.fetch(descriptor) {
                byID[item.id] = item
            }
        }
        return byID
    }

    func preloadEpisodes(ids: Set<String>) throws -> [String: TVEpisode] {
        // `uniqueID IN {...)` over an optional attribute is not translated
        // consistently across SwiftData/CoreData versions. A plain fetch followed
        // by an in-memory ID filter is portable; pushEpisodes already reads this
        // table in the same sync pass.
        let episodes = try modelContext.fetch(FetchDescriptor<TVEpisode>())
        var byID: [String: TVEpisode] = [:]
        for episode in episodes {
            guard let id = episode.uniqueID else { continue }
            let canonical = EpisodeIdentifier.canonical(id) ?? id
            // Index both spellings so a remote row written by either client matches.
            if ids.contains(id) { byID[id] = episode }
            if ids.contains(canonical) { byID[canonical] = episode }
        }
        return byID
    }

    /// Whether a cloud row carries any value the local copy would adopt (or needs to push).
    ///
    /// Must stay in sync with the fields merged in `applyRemoteMedia` and posted by
    /// `postMediaRows`: state, canonical taste, soft-delete, poster, palette and `date_added`.
    /// Arguing about a missing optional key is deliberate — `nil` on either side means "no
    /// opinion", not "clear it".
    func remoteMediaDiffers(_ local: MediaItem, from remote: RemoteMediaItem) -> Bool {
        if local.stateValue != remote.state { return true }
        if TasteValue.canonicalRaw(local.tasteValue) != TasteValue.canonicalRaw(remote.taste) { return true }
        if local.isSoftDeleted != remote.is_soft_deleted { return true }

        if let custom = remote.custom_poster_url {
            if custom != local.customPosterURL { return true }
        } else if local.customPosterURL != nil {
            return true
        }

        let paletteDiffers = (remote.theme_color_hex != nil && remote.theme_color_hex != local.themeColorHex)
            || (remote.theme_secondary_color_hex != nil && remote.theme_secondary_color_hex != local.themeSecondaryColorHex)
            || (remote.theme_muted_color_hex != nil && remote.theme_muted_color_hex != local.themeMutedColorHex)
        if paletteDiffers { return true }

        if let raw = remote.date_added, let remoteDate = parseISO8601(raw) {
            guard let localDate = local.dateAdded else { return true }
            if abs(remoteDate.timeIntervalSince(localDate)) > 0.5 { return true }
        }
        return false
    }

    /// Applies remote media rows locally.
    ///
    /// Unless [force] is set, a row is only taken when the cloud copy is newer than the
    /// local edit (last-writer-wins) — the old code overwrote local unconditionally, so an
    /// edit made on another device could be replaced by an older cloud row. Soft-deletes
    /// count as a difference, so a delete now propagates both ways.
    func applyRemoteMedia(
        _ rawRemoteItems: [RemoteMediaItem],
        filterIDs: Set<String>? = nil,
        force: Bool = false
    ) async throws -> Int {
        let remoteItems = rawRemoteItems.filter { item in
            guard let filter = filterIDs else { return true }
            return filter.contains(item.media_id)
        }
        guard !remoteItems.isEmpty else { return 0 }

        let existingByID = try preloadMedia(ids: Set(remoteItems.map(\.media_id)))
        var pulledCount = 0
        for remote in remoteItems {
            let mediaID = remote.media_id
            if let existing = existingByID[mediaID] {
                let remoteTime = SyncTimestamps.remoteEditTime(
                    lastInteraction: parseISO8601(remote.last_interaction_date),
                    updatedAt: parseISO8601(remote.updated_at)
                )
                let remoteIsNewer = force || remoteTime > existing.syncEditTime
                let becameCompleted = remote.state == MediaState.completedRaw
                    && existing.stateValue != remote.state
                var changed = false

                if remoteIsNewer {
                    if existing.stateValue != remote.state {
                        if existing.type == .tvShow, let newState = MediaState(rawValue: remote.state) {
                            // Shows route through the ledger so cycles and rewatch counts move.
                            // Movies keep the direct path: the movie event is recorded below and
                            // completing a cycle as well would create a second, empty one.
                            existing.applyRemoteState(
                                newState,
                                at: parseISO8601(remote.last_state_change_date ?? "")
                            )
                        } else {
                            existing.stateValue = remote.state
                        }
                        changed = true
                    }
                    // Store the canonical spelling so a legacy value pulled from the cloud heals
                    // locally and the next push carries the fix back.
                    let canonicalTaste = TasteValue.canonicalRaw(remote.taste)
                    if existing.tasteValue != canonicalTaste {
                        existing.tasteValue = canonicalTaste
                        changed = true
                    }
                    // The flag alone is not enough. `purgeSoftDeleted` reads `softDeletedAt` to
                    // decide whether the undo window has passed, and treats a missing one as
                    // "never" — so a title deleted on another device would hide correctly and
                    // then sit invisible for good, its events and images kept forever.
                    if existing.isSoftDeleted != remote.is_soft_deleted {
                        existing.isSoftDeleted = remote.is_soft_deleted
                        existing.softDeletedAt = remote.is_soft_deleted
                            ? (existing.softDeletedAt ?? Date())
                            : nil
                        changed = true
                    }
                    // Absent means "no opinion"; "" means a deliberate reset.
                    if let custom = remote.custom_poster_url, custom != existing.customPosterURL {
                        existing.customPosterURL = custom
                        changed = true
                    }
                    if let raw = remote.last_interaction_date, let d = parseISO8601(raw),
                       d > (existing.lastInteractionDate ?? .distantPast) {
                        existing.lastInteractionDate = d
                        changed = true
                    }
                    if let raw = remote.last_state_change_date, let d = parseISO8601(raw),
                       d > (existing.lastStateChangeDate ?? .distantPast) {
                        existing.lastStateChangeDate = d
                        changed = true
                    }
                }

                // The palette is derived, not a conflict: adopt a remote one that differs so a
                // poster-only change still reaches the other Mac.
                let remoteHasPalette = remote.theme_color_hex != nil
                    || remote.theme_secondary_color_hex != nil
                    || remote.theme_muted_color_hex != nil
                if remoteHasPalette,
                   remote.theme_color_hex != existing.themeColorHex
                    || remote.theme_secondary_color_hex != existing.themeSecondaryColorHex
                    || remote.theme_muted_color_hex != existing.themeMutedColorHex {
                    existing.themeColorHex = remote.theme_color_hex ?? existing.themeColorHex
                    existing.themeSecondaryColorHex = remote.theme_secondary_color_hex ?? existing.themeSecondaryColorHex
                    existing.themeMutedColorHex = remote.theme_muted_color_hex ?? existing.themeMutedColorHex
                    changed = true
                }

                // Added date only moves backwards: the device that held the title longest wins.
                if let raw = remote.date_added, let d = parseISO8601(raw) {
                    if existing.dateAdded == nil || d < (existing.dateAdded ?? .distantFuture) {
                        existing.dateAdded = d
                        changed = true
                    }
                }

                guard changed else { continue }
                // A pulled state transition (e.g. into Completed) changes the smart badge;
                // `.progress` alone left `storedSmartBadgeLabel` stale until a later heal.
                existing.syncCachedProperties(dirty: [.progress, .badge])
                // Only movies get the movie-shaped event, and only on the transition into
                // Completed — running it on every changed pull re-logged the same watch.
                if becameCompleted, existing.stateValue == MediaState.completedRaw, existing.type == .movie {
                    WatchHistoryCoordinator.recordImportedMovie(
                        mediaID: remote.media_id,
                        watchedAt: existing.lastStateChangeDate ?? Date(),
                        runtimeMinutes: existing.cachedRuntime,
                        context: modelContext
                    )
                }
                pulledCount += 1
            } else {
                // Deleted on another device before this Mac ever had it. Creating a row would pull
                // the metadata of something that can never be shown; if it is restored it arrives
                // again as an ordinary row with a fresh `updated_at`, and is created then.
                guard !remote.is_soft_deleted else { continue }

                // Media title doesn't exist locally yet -> create stub and schedule metadata refresh.
                // Use the shared canonicalisation: another client may write "TV", "Series" or
                // "TV Show", and this app itself pushes "TV Show".
                let mediaType = Self.mediaType(forRemoteType: remote.type, mediaID: remote.media_id)
                let tmdbID = Int(remote.media_id.split(separator: "_").last ?? "") ?? 0
                if tmdbID > 0 {
                    let imported = await BackgroundDataService(modelContainer: modelContext.container)
                        .createNewMediaItem(
                            uniqueID: remote.media_id,
                            tmdbID: tmdbID,
                            type: mediaType,
                            title: MediaItem.importPlaceholder,
                            overview: "",
                            posterURL: nil,
                            releaseDateString: nil
                        )
                    // Apply pulled tracking state without another point fetch when the
                    // imported model is already registered in this context.
                    if let id = imported.id,
                       let fresh = modelContext.model(for: id) as? MediaItem {
                        fresh.stateValue = remote.state
                        fresh.tasteValue = remote.taste
                        fresh.isSoftDeleted = remote.is_soft_deleted
                        // A title imported from the cloud was added *there* first.
                        if let addedStr = remote.date_added, let d = parseISO8601(addedStr) {
                            fresh.dateAdded = d
                        }
                        fresh.syncCachedProperties(dirty: .all)
                    }
                    pulledCount += 1
                }
            }
        }

        return pulledCount
    }

    /// Fetch + apply for the user-approved selective sync, which explicitly opts into the
    /// cloud copy (hence `force`).
    func pullMediaItems(syncKey: String, filterIDs: Set<String>? = nil, since: String? = nil) async throws -> Int {
        let remote = try await fetchRemoteMedia(syncKey: syncKey, since: since)
        return try await applyRemoteMedia(remote, filterIDs: filterIDs, force: true)
    }

    /// Removes voided ledger rows whose title no longer exists locally. Their voids
    /// were pushed earlier in this sync, so the rows are redundant; keeping them
    /// would let dead media accumulate in stats and cycle queries.
    func drainOrphanedLedgerRows() {
        var itemDescriptor = FetchDescriptor<MediaItem>()
        itemDescriptor.propertiesToFetch = [\.id]
        let localIDs = Set(((try? modelContext.fetch(itemDescriptor)) ?? []).map(\.id))
        guard !localIDs.isEmpty else { return }

        let events = (try? modelContext.fetch(FetchDescriptor<WatchEvent>())) ?? []
        for event in events where !localIDs.contains(event.mediaID) && event.voidedAt != nil {
            modelContext.delete(event)
        }
        let cycles = (try? modelContext.fetch(FetchDescriptor<WatchCycle>())) ?? []
        for cycle in cycles where !localIDs.contains(cycle.mediaID) && cycle.state == .archived {
            modelContext.delete(cycle)
        }
    }

    /// Applies remote episode watch state locally, newest-wins unless [force] is set.
    func applyRemoteEpisodes(_ remoteEpisodes: [RemoteEpisode], force: Bool = false) async throws -> Int {
        guard !remoteEpisodes.isEmpty else { return 0 }

        let existingByID = try preloadEpisodes(ids: Set(remoteEpisodes.map(\.episode_id)))
        var pulledCount = 0
        for remote in remoteEpisodes {
            let epID = remote.episode_id
            let canonicalEPID = EpisodeIdentifier.canonical(epID) ?? epID
            if let ep = existingByID[epID] ?? existingByID[canonicalEPID] {
                let correctedDate = parseISO8601(remote.watched_date)
                let dateChanged = ep.isWatched && remote.is_watched
                    && SyncTimestamps.editTimesDiffer(ep.watchedDate, correctedDate)
                guard SyncTimestamps.episodeNeedsUpdate(
                    isWatched: ep.isWatched,
                    remoteIsWatched: remote.is_watched,
                    watchedDate: ep.watchedDate,
                    remoteWatchedDate: correctedDate
                ) else { continue }
                if !force {
                    let remoteTime = parseISO8601(remote.updated_at) ?? .distantPast
                    guard remoteTime > ep.syncEditTime else { continue }
                }
                if ep.isWatched != remote.is_watched {
                    // Route through the model's own mutation path so season/show counters,
                    // cached runtime, remaining count and first-watch stay correct.
                    ep.applyWatchedState(
                        remote.is_watched,
                        date: remote.is_watched
                            ? (correctedDate ?? ep.watchedDate ?? ep.lastWatchedDate ?? Date())
                            : nil,
                        updatesInteractionDate: false
                    )
                } else if let correctedDate {
                    // Date-only correction: the projection moves, the counters must not.
                    ep.watchedDate = correctedDate
                    ep.lastWatchedDate = correctedDate
                }
                if remote.is_watched {
                    // "Watched this year" reads WatchEvents, which only local mutations and
                    // imports created. A watch that arrived via sync marked the episode but
                    // never logged a WatchEvent, so its time never showed up.
                    WatchHistoryCoordinator.recordImportedEpisode(
                        mediaID: remote.show_id,
                        episodeID: remote.episode_id,
                        watchedAt: ep.watchedDate ?? ep.lastWatchedDate ?? Date(),
                        runtimeMinutes: ep.runtime,
                        context: modelContext
                    )
                    // A corrected date has to move the ledger too: `recordImportedEpisode`
                    // deliberately leaves an existing event alone, so without this the year review
                    // — which reads events, not the episode projection — would keep the old time.
                    if dateChanged, let correctedDate {
                        WatchHistoryCoordinator.updateEpisodeWatchDate(
                            mediaID: remote.show_id,
                            episodeID: remote.episode_id,
                            watchedAt: correctedDate,
                            runtimeMinutes: ep.runtime,
                            context: modelContext
                        )
                    }
                }
                pulledCount += 1
            }
        }

        return pulledCount
    }

    /// Fetch + apply (used by the selective sync, which opts into the cloud copy).
    func pullEpisodes(syncKey: String, since: String? = nil) async throws -> Int {
        let remote = try await fetchRemoteEpisodes(syncKey: syncKey, since: since)
        return try await applyRemoteEpisodes(remote, force: true)
    }

    func applyRemoteCollections(_ remote: [RemoteCollection], force: Bool = false) async throws -> Int {
        guard !remote.isEmpty else { return 0 }
        var pulledCount = 0
        for item in remote {
            guard let uuid = UUID(uuidString: item.collection_id) else { continue }
            let descriptor = FetchDescriptor<MediaCollection>(predicate: #Predicate { $0.id == uuid })
            let existing = try? modelContext.fetch(descriptor).first
            let remoteTime = parseISO8601(item.updated_at) ?? .distantPast

            if let existing {
                if item.is_deleted {
                    if force || remoteTime > (existing.updatedAt ?? .distantPast) {
                        modelContext.delete(existing)
                        pulledCount += 1
                    }
                    continue
                }
                let localRules = existing.smartRulesData.flatMap { String(data: $0, encoding: .utf8) }
                let differs = existing.name != item.name
                    || existing.systemImage != item.system_image
                    || (existing.notes ?? "") != (item.notes ?? "")
                    || existing.isPinned != item.is_pinned
                    || existing.completedItemIDs != item.completed_item_ids
                    || localRules != item.smart_rules
                guard differs else { continue }
                guard force || remoteTime > (existing.updatedAt ?? .distantPast) else { continue }
                existing.name = item.name
                existing.systemImage = item.system_image
                existing.notes = item.notes
                existing.isPinned = item.is_pinned
                existing.completedItemIDs = item.completed_item_ids
                existing.smartRulesData = item.smart_rules.flatMap { $0.data(using: .utf8) }
                existing.updatedAt = remoteTime
                pulledCount += 1
            } else if !item.is_deleted {
                let created = MediaCollection(id: uuid, name: item.name, systemImage: item.system_image, isSmart: item.is_smart)
                created.notes = item.notes
                created.isPinned = item.is_pinned
                created.completedItemIDs = item.completed_item_ids
                created.smartRulesData = item.smart_rules.flatMap { $0.data(using: .utf8) }
                created.updatedAt = remoteTime
                modelContext.insert(created)
                pulledCount += 1
            }
        }
        return pulledCount
    }

    func applyRemoteCollectionItems(_ remote: [RemoteCollectionItem]) async throws -> Int {
        guard !remote.isEmpty else { return 0 }
        let collections = try modelContext.fetch(FetchDescriptor<MediaCollection>())
        // Cloud ids are UUIDs but their case is client-dependent; match lowercased.
        // Duplicate UUIDs should be impossible, but a race can create them, so pick
        // deterministically (oldest, then UUID) rather than an arbitrary row.
        let ordered = collections.sorted { lhs, rhs in
            let left = lhs.updatedAt ?? .distantPast
            let right = rhs.updatedAt ?? .distantPast
            if left != right { return left < right }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let byID = Dictionary(
            ordered.map { ($0.id.uuidString.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var mediaCache: [String: MediaItem] = [:]
        var pulledCount = 0
        for row in remote {
            guard let collection = byID[row.collection_id.lowercased()] else { continue }
            let has = collection.items.contains { $0.id == row.media_id }
            if row.is_deleted {
                if has {
                    collection.items.removeAll { $0.id == row.media_id }
                    collection.completedItemIDs.removeAll { $0 == row.media_id }
                    pulledCount += 1
                }
            } else if !has {
                let media: MediaItem?
                if let cached = mediaCache[row.media_id] {
                    media = cached
                } else {
                    let id = row.media_id
                    let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
                    media = try? modelContext.fetch(descriptor).first
                    if let media { mediaCache[row.media_id] = media }
                }
                if let media {
                    collection.items.append(media)
                    pulledCount += 1
                }
            }
        }
        return pulledCount
    }

    func applyRemoteWatchCycles(_ remote: [RemoteWatchCycle]) async throws -> Int {
        guard !remote.isEmpty else { return 0 }
        var itemDescriptor = FetchDescriptor<MediaItem>()
        itemDescriptor.propertiesToFetch = [\.id]
        let localMediaIDs = Set(((try? modelContext.fetch(itemDescriptor)) ?? []).map(\.id))
        var pulledCount = 0
        for item in remote {
            guard let uuid = UUID(uuidString: item.cycle_id) else { continue }
            let descriptor = FetchDescriptor<WatchCycle>(predicate: #Predicate { $0.id == uuid })
            let remoteCompleted = parseISO8601(item.completed_at)
            if let existing = try? modelContext.fetch(descriptor).first {
                // Converge any state change — including paused/archived — using the
                // remote row's own update stamp.
                let remoteUpdated = parseISO8601(item.updated_at)
                let remoteTime = remoteUpdated ?? cycleChangeTime(
                    startedAt: parseISO8601(item.started_at) ?? .distantPast,
                    completedAt: remoteCompleted
                )
                let localTime = existing.stateChangedAt ?? cycleChangeTime(
                    startedAt: existing.startedAt,
                    completedAt: existing.completedAt
                )
                guard remoteTime > localTime else { continue }
                existing.stateRaw = item.state
                existing.stateChangedAt = remoteUpdated ?? Date()
                existing.completedAt = remoteCompleted
                existing.isComplete = item.is_complete
                pulledCount += 1
            } else {
                // Never create history for a title this device does not have (purged
                // or deleted elsewhere). Existing rows still accept updates.
                guard localMediaIDs.contains(item.media_id) else { continue }
                let created = WatchCycle(
                    id: uuid,
                    mediaID: item.media_id,
                    kind: WatchCycleKind(rawValue: item.kind) ?? .movie,
                    startedAt: parseISO8601(item.started_at) ?? Date(),
                    completedAt: remoteCompleted,
                    state: WatchCycleState(rawValue: item.state) ?? .active,
                    isBackfilled: true,
                    isRewatch: item.is_rewatch,
                    isComplete: item.is_complete,
                    scopeEpisodeIDs: item.scope_episode_ids,
                    stateChangedAt: parseISO8601(item.updated_at)
                )
                modelContext.insert(created)
                pulledCount += 1
            }
        }
        return pulledCount
    }

    func applyRemoteWatchEvents(_ remote: [RemoteWatchEvent]) async throws -> Int {
        guard !remote.isEmpty else { return 0 }
        var itemDescriptor = FetchDescriptor<MediaItem>()
        itemDescriptor.propertiesToFetch = [\.id]
        let localMediaIDs = Set(((try? modelContext.fetch(itemDescriptor)) ?? []).map(\.id))
        var pulledCount = 0
        for item in remote {
            guard let uuid = UUID(uuidString: item.event_id) else { continue }
            let descriptor = FetchDescriptor<WatchEvent>(predicate: #Predicate { $0.id == uuid })
            let remoteVoided = parseISO8601(item.voided_at)

            if let existing = try? modelContext.fetch(descriptor).first {
                if existing.voidedAt == nil, remoteVoided != nil {
                    existing.voidedAt = remoteVoided
                    MediaStateService.notifyLedgerChanged()
                    pulledCount += 1
                }
                continue
            }
            // Existing rows always accept a void; only *creating* history requires the
            // title to exist locally.
            guard localMediaIDs.contains(item.media_id) else { continue }
            // Bounded like every other edit stamp: an event cannot be watched after it was
            // written, and the old Android formatter stamped local time as UTC (hours ahead,
            // occasionally past midnight).
            let watchedAt = SyncTimestamps.clampToNow(parseISO8601(item.watched_at) ?? Date())
            // The media/episode pull synthesises an event when a watch arrives without history
            // (so the story reads continuously), and its dedup key differs from the origin
            // device's — without this check the same watch would be logged twice.
            if hasEquivalentEvent(mediaID: item.media_id, episodeID: item.episode_id, watchedAt: watchedAt) { continue }

            let created = WatchEvent(
                id: uuid,
                cycleID: UUID(uuidString: item.cycle_id) ?? UUID(),
                mediaID: item.media_id,
                episodeID: item.episode_id,
                watchedAt: watchedAt,
                source: WatchEventSource(rawValue: item.source) ?? .imported,
                timezoneIdentifier: item.timezone_identifier,
                runtimeMinutes: item.runtime_minutes,
                voidedAt: remoteVoided,
                deduplicationKey: item.deduplication_key,
                isBackfilled: true
            )
            modelContext.insert(created)
            pulledCount += 1
        }
        return pulledCount
    }

    /// True when a local event already covers the same watch on the same day.
    /// True when the ledger already holds this viewing.
    ///
    /// Episode ids are compared *canonically* (see `EpisodeIdentifier`): the legacy
    /// `{show}_{s}_{e}` and `tv_{show}_s{s}_e{e}` spellings were compared literally, so the same
    /// watch recorded here and pulled back from Android counted as two. The instants are compared
    /// as instants rather than by local calendar day, because a stamp written from local
    /// wall-clock time can cross midnight — which is how one watch came to show on two days in
    /// Year in Review.
    func hasEquivalentEvent(mediaID: String, episodeID: String?, watchedAt: Date) -> Bool {
        let descriptor = FetchDescriptor<WatchEvent>(
            predicate: #Predicate { $0.mediaID == mediaID && $0.voidedAt == nil }
        )
        guard let candidates = try? modelContext.fetch(descriptor) else { return false }
        let target = EpisodeIdentifier.canonical(episodeID)
        return candidates.contains { candidate in
            EpisodeIdentifier.canonical(candidate.episodeID) == target
                && SyncTimestamps.isSameWatch(candidate.watchedAt, watchedAt)
        }
    }
}
