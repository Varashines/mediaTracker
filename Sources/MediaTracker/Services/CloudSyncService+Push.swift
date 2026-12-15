import Foundation
import SwiftData

// MARK: - Push
extension CloudSyncService {
    func pushMediaItems(
        syncKey: String,
        since: TimeInterval = 0,
        remoteById: [String: RemoteMediaItem]? = nil
    ) async throws -> Int {
        var descriptor = FetchDescriptor<MediaItem>()
        descriptor.propertiesToFetch = [
            \.id, \.typeValue, \.stateValue, \.tasteValue, \.customPosterURL,
            \.isSoftDeleted, \.lastInteractionDate, \.lastStateChangeDate, \.lastUpdated,
            \.dateAdded, \.themeColorHex, \.themeMutedColorHex, \.themeSecondaryColorHex
        ]

        let localItems = try modelContext.fetch(descriptor)
        let dirtyItems = localItems.filter { item in
            if let remoteById {
                // Full reconcile (performSync): push only when this device's edit is newer
                // than the cloud row, or the row isn't there yet. Never overwrite a newer
                // remote edit — the old unconditional push silently clobbered edits made on
                // another device.
                guard let remote = remoteById[item.id] else { return true }
                let remoteTime = SyncTimestamps.remoteEditTime(
                    lastInteraction: parseISO8601(remote.last_interaction_date),
                    updatedAt: parseISO8601(remote.updated_at)
                )
                return item.syncEditTime > remoteTime
            }
            // Watermark push. backupToCloud passes since: 0 to force-push everything.
            if since == 0 { return true }
            return item.syncEditTime.timeIntervalSince1970 > since
        }

        guard !dirtyItems.isEmpty else { return 0 }

        // Two shapes, so two runs.
        //
        let pushedCount = try await postMediaRows(dirtyItems, syncKey: syncKey)

        return pushedCount
    }

    /// Posts media rows in batches that PostgREST will accept.
    ///
    /// Two shapes, so two runs. A row with a palette sends the three colour keys; a row without
    /// sends none — see `RemoteMediaItem.encode`. PostgREST needs every object in one request to
    /// carry the same keys, and refuses the request in full when they differ (PGRST102), so the two
    /// cannot travel together. Splitting here is what keeps a title added a minute ago, whose colour
    /// has not been extracted yet, from failing the push of the other ninety-nine.
    ///
    /// Both push paths go through this, because the one that does not is the one that keeps failing.
    func postMediaRows(_ items: [MediaItem], syncKey: String) async throws -> Int {
        let chunkSize = 100
        var pushedCount = 0

        // Group by the exact key set the encoder will produce. Two optional riders are omitted
        // when this device has nothing to say about them — the palette (all three colours or
        // none) and the poster (absent when the device holds none) — so a mixed batch would send
        // objects with different keys and PostgREST rejects the whole thing with PGRST102.
        struct RowShape: Hashable {
            let hasPalette: Bool
            let hasPoster: Bool
        }
        func shape(of item: MediaItem) -> RowShape {
            RowShape(
                hasPalette: item.themeColorHex != nil
                    || item.themeMutedColorHex != nil
                    || item.themeSecondaryColorHex != nil,
                hasPoster: item.customPosterURL != nil
            )
        }
        let groups = Dictionary(grouping: items, by: shape(of:))

        for group in groups.values where !group.isEmpty {
            for chunk in stride(from: 0, to: group.count, by: chunkSize) {
                let slice = Array(group[chunk..<min(chunk + chunkSize, group.count)])
                let payloads: [RemoteMediaItem] = slice.map { item in
                    RemoteMediaItem(
                        user_id: syncKey,
                        media_id: item.id,
                        type: item.typeValue,
                        state: item.stateValue,
                        taste: item.tasteValue,
                        custom_poster_url: item.customPosterURL,
                        is_soft_deleted: item.isSoftDeleted,
                        last_interaction_date: item.lastInteractionDate.map { iso8601Formatter.string(from: $0) },
                        last_state_change_date: item.lastStateChangeDate.map { iso8601Formatter.string(from: $0) },
                        date_added: item.dateAdded.map { iso8601Formatter.string(from: $0) },
                        theme_color_hex: item.themeColorHex,
                        theme_muted_color_hex: item.themeMutedColorHex,
                        theme_secondary_color_hex: item.themeSecondaryColorHex,
                        updated_at: iso8601Formatter.string(from: Date())
                    )
                }

                try await postResilient(endpoint: "user_media", syncKey: syncKey, rows: payloads)
                pushedCount += slice.count
            }
        }

        return pushedCount
    }

    func pushEpisodes(
        syncKey: String,
        since: TimeInterval = 0,
        remoteById: [String: RemoteEpisode]? = nil
    ) async throws -> Int {
        let descriptor = FetchDescriptor<TVEpisode>()
        let episodes = try modelContext.fetch(descriptor)
        // The wire format keeps the legacy `{show}_{s}_{e}` spelling, but another
        // client may write the canonical form. Index the remote rows by canonical id
        // so matching works in either direction.
        let remoteByCanonical: [String: RemoteEpisode] = (remoteById ?? [:]).reduce(into: [:]) { map, entry in
            let canonical = EpisodeIdentifier.canonical(entry.key) ?? entry.key
            if map[canonical] == nil { map[canonical] = entry.value }
        }

        let dirtyEpisodes = episodes.filter { ep in
            if let remoteById {
                // Reconcile: push only when this device's watch state is newer than the
                // cloud row, or the row isn't there yet. Un-watches count as changes too.
                let epID = ep.uniqueID ?? ep.showID.map { "tv_\($0)_s\(ep.seasonNumber)_e\(ep.episodeNumber)" } ?? ""
                let canonicalID = EpisodeIdentifier.canonical(epID) ?? epID
                let remote = remoteById[epID]
                    ?? remoteByCanonical[canonicalID]
                guard let remote else { return ep.isWatched }
                if ep.isWatched == remote.is_watched { return false }
                // An un-watch has no date of its own: clearing the projection clears watchedDate
                // and lastWatchedDate, so `syncEditTime` falls back to the distant past and every
                // rewatch looked older than the cloud row. That is why starting a rewatch on this
                // Mac never reached the other device. A cleared state is a deliberate act, so it
                // wins without a timestamp to argue with.
                if !ep.isWatched { return true }
                let remoteTime = parseISO8601(remote.updated_at) ?? .distantPast
                return ep.syncEditTime > remoteTime
            }
            // A full backup sends everything, including the rows whose state is "unwatched" —
            // which is a state, not an absence.
            if since == 0 { return true }
            return ep.syncEditTime.timeIntervalSince1970 > since
        }

        guard !dirtyEpisodes.isEmpty else { return 0 }

        let chunkSize = 100
        var pushedCount = 0

        for chunk in stride(from: 0, to: dirtyEpisodes.count, by: chunkSize) {
            let slice = Array(dirtyEpisodes[chunk..<min(chunk + chunkSize, dirtyEpisodes.count)])
            let payloads: [RemoteEpisode] = slice.compactMap { ep in
                guard let showID = ep.showID else { return nil }
                let epID = ep.uniqueID ?? "tv_\(showID)_s\(ep.seasonNumber)_e\(ep.episodeNumber)"
                return RemoteEpisode(
                    user_id: syncKey,
                    episode_id: epID,
                    show_id: "tv_\(showID)",
                    season_number: ep.seasonNumber,
                    episode_number: ep.episodeNumber,
                    is_watched: ep.isWatched,
                    watched_date: ep.watchedDate.map { iso8601Formatter.string(from: $0) },
                    updated_at: iso8601Formatter.string(from: Date())
                )
            }

            try await postResilient(endpoint: "user_episodes", syncKey: syncKey, rows: payloads)
            pushedCount += payloads.count
        }

        return pushedCount
    }

    func pushCollections(syncKey: String, remoteById: [String: RemoteCollection]) async throws -> Int {
        let remoteByID = lowercaseKeyed(remoteById)
        let local = try modelContext.fetch(FetchDescriptor<MediaCollection>())
        let dirty = local.filter { collection in
            guard let remote = remoteByID[collection.id.uuidString.lowercased()] else { return true }
            let remoteTime = parseISO8601(remote.updated_at) ?? .distantPast
            return (collection.updatedAt ?? .distantPast) > remoteTime
        }
        guard !dirty.isEmpty else { return 0 }

        let chunkSize = 100
        var pushedCount = 0
        for chunk in stride(from: 0, to: dirty.count, by: chunkSize) {
            let slice = Array(dirty[chunk..<min(chunk + chunkSize, dirty.count)])
            let payloads = slice.map { collection in
                RemoteCollection(
                    user_id: syncKey,
                    collection_id: remoteByID[collection.id.uuidString.lowercased()]?.collection_id ?? collection.id.uuidString,
                    name: collection.name,
                    system_image: collection.systemImage,
                    notes: collection.notes,
                    is_pinned: collection.isPinned,
                    is_smart: collection.isSmart,
                    smart_rules: collection.smartRulesData.flatMap { String(data: $0, encoding: .utf8) },
                    completed_item_ids: collection.completedItemIDs,
                    is_deleted: false,
                    updated_at: iso8601Formatter.string(from: Date())
                )
            }
            try await postResilient(endpoint: "user_collections", syncKey: syncKey, rows: payloads)
            pushedCount += slice.count
        }
        return pushedCount
    }

    /// Posts a tombstone for a collection so its deletion propagates to other devices.
    ///
    /// macOS removes collection rows outright, so there is no local row left to push a
    /// tombstone for — the delete path must call this *before* deleting. Takes primitives
    /// rather than the `@Model` so it can be called from a detached `Task`.
    func markCollectionDeleted(
        id: UUID,
        name: String,
        systemImage: String,
        notes: String?,
        isPinned: Bool,
        isSmart: Bool,
        smartRules: String?,
        completedItemIDs: [String]
    ) async {
        let syncKey = Self.getOrGenerateSyncKey()
        guard !Self.supabaseURL.isEmpty, !Self.supabaseAnonKey.isEmpty, !syncKey.isEmpty else { return }
        let payload = RemoteCollection(
            user_id: syncKey,
            collection_id: id.uuidString,
            name: name,
            system_image: systemImage,
            notes: notes,
            is_pinned: isPinned,
            is_smart: isSmart,
            smart_rules: smartRules,
            completed_item_ids: completedItemIDs,
            is_deleted: true,
            updated_at: iso8601Formatter.string(from: Date())
        )
        do {
            try await postRemote(endpoint: "user_collections", syncKey: syncKey, body: [payload])
        } catch {
            AppLogger.error("markCollectionDeleted failed: \(error.localizedDescription)", logger: AppLogger.sync)
        }
    }

    /// Reconciles collection membership (the join table): upserts the local set, tombstones
    /// rows removed locally, and returns the number of rows pushed.
    func pushCollectionItems(syncKey: String, remote: [RemoteCollectionItem]) async throws -> Int {
        let collections = try modelContext.fetch(FetchDescriptor<MediaCollection>())
        var desired: [String: Set<String>] = [:]
        for collection in collections where !collection.isSmart {
            desired[collection.id.uuidString] = Set(collection.items.map { $0.id })
        }

        let now = iso8601Formatter.string(from: Date())
        let remoteByKey = Dictionary(
            remote.map { ("\($0.collection_id.lowercased())|\($0.media_id)", $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var payloads: [RemoteCollectionItem] = []
        for (collectionID, mediaIDs) in desired {
            for mediaID in mediaIDs {
                let existing = remoteByKey["\(collectionID.lowercased())|\(mediaID)"]
                guard existing?.is_deleted != false else { continue }
                payloads.append(RemoteCollectionItem(
                    user_id: syncKey,
                    collection_id: existing?.collection_id ?? collectionID,
                    media_id: mediaID,
                    is_deleted: false,
                    updated_at: now
                ))
            }
        }
        // Tombstone rows that are still in the cloud but no longer local — but only while the
        // collection itself still exists (a whole-collection delete is handled above).
        for row in remote where !row.is_deleted {
            // Resolve the local key case-insensitively — the cloud may store the id in a
            // different case, and looking it up raw would read as "not local" and tombstone a
            // membership that is in fact still here.
            guard let localKey = desired.keys.first(where: { $0.lowercased() == row.collection_id.lowercased() }) else { continue }
            if desired[localKey]?.contains(row.media_id) != true {
                payloads.append(RemoteCollectionItem(user_id: syncKey, collection_id: row.collection_id, media_id: row.media_id, is_deleted: true, updated_at: now))
            }
        }

        guard !payloads.isEmpty else { return 0 }
        let chunkSize = 200
        var pushedCount = 0
        for chunk in stride(from: 0, to: payloads.count, by: chunkSize) {
            let slice = Array(payloads[chunk..<min(chunk + chunkSize, payloads.count)])
            try await postResilient(endpoint: "user_collection_items", syncKey: syncKey, rows: slice)
            pushedCount += slice.count
        }
        return pushedCount
    }

    func pushWatchCycles(syncKey: String, remoteById: [String: RemoteWatchCycle], watermark: String? = nil) async throws -> Int {
        let remoteByID = lowercaseKeyed(remoteById)
        let local = try modelContext.fetch(FetchDescriptor<WatchCycle>())
        let dirty = local.filter { cycle in
            // A watermarked fetch omits unchanged rows, so "absent" means "unchanged", not
            // "never pushed" — only send one this device actually moved since the last sync.
            guard let remote = remoteByID[cycle.id.uuidString.lowercased()] else {
                return changedSince(cycle.startedAt, watermark) || changedSince(cycle.completedAt, watermark)
            }
            let remoteTime = cycleChangeTime(
                startedAt: parseISO8601(remote.started_at) ?? .distantPast,
                completedAt: parseISO8601(remote.completed_at)
            )
            return cycleChangeTime(startedAt: cycle.startedAt, completedAt: cycle.completedAt) > remoteTime
        }
        guard !dirty.isEmpty else { return 0 }

        let chunkSize = 100
        var pushedCount = 0
        for chunk in stride(from: 0, to: dirty.count, by: chunkSize) {
            let slice = Array(dirty[chunk..<min(chunk + chunkSize, dirty.count)])
            let payloads = slice.map { cycle in
                RemoteWatchCycle(
                    user_id: syncKey,
                    cycle_id: remoteByID[cycle.id.uuidString.lowercased()]?.cycle_id ?? cycle.id.uuidString,
                    media_id: cycle.mediaID,
                    kind: cycle.kindRaw,
                    started_at: iso8601Formatter.string(from: cycle.startedAt),
                    completed_at: cycle.completedAt.map { iso8601Formatter.string(from: $0) },
                    state: cycle.stateRaw,
                    is_rewatch: cycle.isRewatch,
                    is_complete: cycle.isComplete,
                    scope_episode_ids: cycle.scopeEpisodeIDs,
                    is_backfilled: cycle.isBackfilled,
                    updated_at: iso8601Formatter.string(from: Date())
                )
            }
            try await postResilient(endpoint: "user_watch_cycles", syncKey: syncKey, rows: payloads)
            pushedCount += slice.count
        }
        return pushedCount
    }

    func pushWatchEvents(syncKey: String, remoteById: [String: RemoteWatchEvent], watermark: String? = nil) async throws -> Int {
        let remoteByID = lowercaseKeyed(remoteById)
        let local = try modelContext.fetch(FetchDescriptor<WatchEvent>())
        let dirty = local.filter { event in
            // Same watermark subtlety as cycles.
            guard let remote = remoteByID[event.id.uuidString.lowercased()] else {
                return changedSince(event.watchedAt, watermark) || changedSince(event.voidedAt, watermark)
            }
            // Events are immutable facts; the only forward change is a void.
            return event.voidedAt != nil && remote.voided_at == nil
        }
        guard !dirty.isEmpty else { return 0 }

        let chunkSize = 100
        var pushedCount = 0
        for chunk in stride(from: 0, to: dirty.count, by: chunkSize) {
            let slice = Array(dirty[chunk..<min(chunk + chunkSize, dirty.count)])
            let payloads = slice.map { event in
                RemoteWatchEvent(
                    user_id: syncKey,
                    event_id: remoteByID[event.id.uuidString.lowercased()]?.event_id ?? event.id.uuidString,
                    cycle_id: event.cycleID.uuidString,
                    media_id: event.mediaID,
                    episode_id: event.episodeID,
                    watched_at: iso8601Formatter.string(from: event.watchedAt),
                    source: event.sourceRaw,
                    timezone_identifier: event.timezoneIdentifier,
                    runtime_minutes: event.runtimeMinutes,
                    voided_at: event.voidedAt.map { iso8601Formatter.string(from: $0) },
                    deduplication_key: event.deduplicationKey,
                    is_backfilled: event.isBackfilled,
                    updated_at: iso8601Formatter.string(from: Date())
                )
            }
            try await postResilient(endpoint: "user_watch_events", syncKey: syncKey, rows: payloads)
            pushedCount += slice.count
        }
        return pushedCount
    }
}
