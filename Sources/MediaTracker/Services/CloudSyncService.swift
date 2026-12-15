import Foundation
import SwiftData

/// High-performance, zero-dependency cloud sync client for Supabase PostgREST.
/// Operates completely via native `URLSession` to keep MediaTracker lean and fast.

/// A sync row that records which tenant it belongs to.
///
/// The sync key used to travel as `user_id=eq.<key>` in every request URL. That put the
/// tenant secret into proxy logs, PostgREST access logs and the on-disk `URLCache`. PostgREST
/// already scopes rows by the `x-sync-key` header through RLS, so the URL filter bought
/// nothing. It is checked client-side instead: a misconfigured policy now degrades to "rows
/// discarded" rather than "another tenant's library imported".
private protocol SyncRow: Decodable {
    var user_id: String { get }
}

@ModelActor
actor CloudSyncService {
    static var supabaseURL: String {
        PreferenceStore.shared.string(AppPreference.cloudSyncURL).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var supabaseAnonKey: String {
        Secrets.value(for: .cloudSyncAnonKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Swappable for tests (the same pattern as `ImageCache.configureForTesting`): the service
    /// otherwise talks to the real Supabase project, so scenario tests stub the transport and
    /// drive the whole fetch → reconcile → apply → push path offline.
    nonisolated(unsafe) static var session: URLSession = .shared

    /// Test-only failure injection for checkpoint ordering. Production never sets this.
    nonisolated(unsafe) static var failSaveForTesting = false
    private var syncStage = "start"

    private func saveBeforeCheckpoint() throws {
        if Self.failSaveForTesting {
            throw NSError(
                domain: "CloudSyncServiceTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Injected save failure"]
            )
        }
        do {
            try modelContext.save()
        }
    }

    private let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private let fallbackISO8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private func parseISO8601(_ string: String?) -> Date? {
        guard let string else { return nil }
        return iso8601Formatter.date(from: string) ?? fallbackISO8601Formatter.date(from: string)
    }

    // MARK: - Secret Sync Key Helpers

    /// Returns the active secret sync key, or generates a fresh high-entropy key if none exists.
    static func getOrGenerateSyncKey() -> String {
        let existing = Secrets.value(for: .cloudSyncKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !existing.isEmpty {
            return existing
        }
        // A key that exists but could not be read (the user dismissed the Keychain prompt, say) must
        // not be replaced: generating a fresh one would silently desynchronise this Mac from the
        // phone, and the old key would only reappear if that item ever became readable again.
        if Secrets.hasItem(.cloudSyncKey) {
            return ""
        }
        let fresh = "mt_sync_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        Secrets.set(fresh, for: .cloudSyncKey)
        return fresh
    }

    // MARK: - Public Two-Way Sync & Backup Entrypoints

    struct ImpactTitleItem: Identifiable, Sendable, Equatable {
        var id: String
        var title: String
        var type: String
        var state: String
        var taste: String
        var posterURL: String?
        var conflictCloudState: String?
        var conflictCloudTaste: String?

        var isConflict: Bool {
            conflictCloudState != nil || conflictCloudTaste != nil
        }
    }

    struct ImpactEpisodeShow: Identifiable, Sendable, Equatable {
        var id: String
        var title: String
        var posterURL: String?
        var episodeCount: Int
    }

    struct SyncImpact: Sendable {
        var titlesToImport: [ImpactTitleItem] = []
        var titlesToUpdate: [ImpactTitleItem] = []
        var titlesToUpload: [ImpactTitleItem] = []
        var episodesToImportShows: [ImpactEpisodeShow] = []
        var episodesToUploadShows: [ImpactEpisodeShow] = []
        var totalEpisodesToImport: Int = 0
        var totalEpisodesToUpload: Int = 0
        var collectionsToImport: [ImpactCollection] = []
        var collectionsToUpload: [ImpactCollection] = []
        /// Watch history: local cycles/events the cloud doesn't have yet.
        var cyclesToUpload: Int = 0
        var eventsToUpload: Int = 0
        var errorDescription: String? = nil

        var totalChanges: Int {
            titlesToImport.count + titlesToUpdate.count + titlesToUpload.count +
                totalEpisodesToImport + totalEpisodesToUpload +
                collectionsToImport.count + collectionsToUpload.count +
                cyclesToUpload + eventsToUpload
        }

        var hasChanges: BooleanLiteralType {
            totalChanges > 0
        }
    }

    struct ImpactCollection: Identifiable, Sendable, Equatable {
        var id: String
        var name: String
        var itemCount: Int
    }

    struct SyncSummary: Sendable {
        var mediaPushed: Int = 0
        var mediaPulled: Int = 0
        var episodesPushed: Int = 0
        var episodesPulled: Int = 0
        var collectionsPushed: Int = 0
        var collectionsPulled: Int = 0
        var collectionItemsPushed: Int = 0
        var collectionItemsPulled: Int = 0
        var cyclesPushed: Int = 0
        var cyclesPulled: Int = 0
        var eventsPushed: Int = 0
        var eventsPulled: Int = 0
        var errorDescription: String? = nil
    }

    /// Dry run impact calculation without mutating SwiftData or Supabase
    func calculateSyncImpact() async -> SyncImpact {
        guard !Self.supabaseURL.isEmpty else {
            return SyncImpact(errorDescription: "Missing Supabase Project URL")
        }
        guard !Self.supabaseAnonKey.isEmpty else {
            return SyncImpact(errorDescription: "Missing Supabase Anon/API Key")
        }
        let syncKey = Self.getOrGenerateSyncKey()
        guard !syncKey.isEmpty else {
            return SyncImpact(errorDescription: "Missing Sync Key")
        }

        var impact = SyncImpact()
        let lastSyncTimestamp = UserDefaults.standard.double(forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
        let watermark = UserDefaults.standard.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)

        do {
            // 1. Fetch remote media (paginated: a single GET truncates at 1000 rows)
            let remoteItems = try await fetchRemoteMedia(syncKey: syncKey, since: watermark)
            let remoteMap = Dictionary(remoteItems.map { ($0.media_id, $0) }, uniquingKeysWith: { first, _ in first })

            var descriptor = FetchDescriptor<MediaItem>()
            descriptor.propertiesToFetch = [\.id, \.title, \.typeValue, \.stateValue, \.tasteValue, \.posterURL, \.customPosterURL, \.isSoftDeleted, \.lastUpdated, \.lastStateChangeDate, \.lastInteractionDate, \.dateAdded, \.themeColorHex, \.themeMutedColorHex, \.themeSecondaryColorHex]
            let localItems = (try? modelContext.fetch(descriptor)) ?? []
            let localMap = Dictionary(localItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

            for remote in remoteItems {
                if let local = localMap[remote.media_id] {
                    // Every field the pull path can merge counts as a difference. Checking
                    // only state/taste/soft-delete made a poster-, palette- or date-added-only
                    // edit invisible in the impact sheet, so selective sync never listed it
                    // and the change never travelled between Macs. Taste is compared
                    // canonically: a legacy "Loved" on this Mac and a canonical "Love" in the
                    // cloud are the same rating, not a conflict.
                    if remoteMediaDiffers(local, from: remote) {
                        // Same rule the sync itself uses: newest edit wins. A "like"/"loved"
                        // change only shows as a cloud update when the cloud copy is actually
                        // newer; otherwise it's this device's upload — not a conflict. The old
                        // version flagged every taste difference as a conflict regardless.
                        let remoteTime = SyncTimestamps.remoteEditTime(
                            lastInteraction: parseISO8601(remote.last_interaction_date),
                            updatedAt: parseISO8601(remote.updated_at)
                        )
                        if remoteTime > local.syncEditTime {
                            impact.titlesToUpdate.append(
                                ImpactTitleItem(
                                    id: local.id,
                                    title: local.title,
                                    type: local.typeValue,
                                    state: local.stateValue,
                                    taste: local.tasteValue,
                                    posterURL: local.effectiveCustomPosterURL ?? local.posterURL,
                                    conflictCloudState: remote.state,
                                    conflictCloudTaste: remote.taste
                                )
                            )
                        } else {
                            impact.titlesToUpload.append(
                                ImpactTitleItem(
                                    id: local.id,
                                    title: local.title,
                                    type: local.typeValue,
                                    state: local.stateValue,
                                    taste: local.tasteValue,
                                    posterURL: local.effectiveCustomPosterURL ?? local.posterURL
                                )
                            )
                        }
                    }
                } else {
                    impact.titlesToImport.append(
                        ImpactTitleItem(
                            id: remote.media_id,
                            title: remote.media_id,
                            type: remote.type,
                            state: remote.state,
                            taste: remote.taste,
                            posterURL: remote.custom_poster_url
                        )
                    )
                }
            }

            for local in localItems {
                if remoteMap[local.id] == nil {
                    // The fetch is watermarked, so a remote row that is simply untouched is
                    // absent too — absent means "unchanged", not "not in the cloud". Only list
                    // it as an upload when this device actually edited it since the last sync.
                    guard changedSince(local.syncEditTime, watermark) else { continue }
                    impact.titlesToUpload.append(
                        ImpactTitleItem(
                            id: local.id,
                            title: local.title,
                            type: local.typeValue,
                            state: local.stateValue,
                            taste: local.tasteValue,
                            posterURL: local.effectiveCustomPosterURL ?? local.posterURL
                        )
                    )
                } else if local.syncEditTime.timeIntervalSince1970 > lastSyncTimestamp,
                          !impact.titlesToUpdate.contains(where: { $0.id == local.id }),
                          !impact.titlesToUpload.contains(where: { $0.id == local.id }) {
                    impact.titlesToUpload.append(
                        ImpactTitleItem(
                            id: local.id,
                            title: local.title,
                            type: local.typeValue,
                            state: local.stateValue,
                            taste: local.tasteValue,
                            posterURL: local.effectiveCustomPosterURL ?? local.posterURL
                        )
                    )
                }
            }

            // 2. Fetch remote episodes (paginated: a single GET truncates at 1000 rows)
            let remoteEps = try await fetchRemoteEpisodes(syncKey: syncKey, since: watermark)
            let remoteEpMap = Dictionary(remoteEps.map { ($0.episode_id, $0.is_watched) }, uniquingKeysWith: { first, _ in first })

            var epDescriptor = FetchDescriptor<TVEpisode>()
            epDescriptor.propertiesToFetch = [\.uniqueID, \.isWatched, \.showID, \.seasonNumber, \.episodeNumber]
            let localEpisodes = (try? modelContext.fetch(epDescriptor)) ?? []

            var mediaDescriptor = FetchDescriptor<MediaItem>()
            mediaDescriptor.propertiesToFetch = [\.id, \.title, \.posterURL, \.customPosterURL]
            let allMedia = (try? modelContext.fetch(mediaDescriptor)) ?? []
            let mediaByNumericID: [Int: MediaItem] = Dictionary(
                allMedia.compactMap { item in
                    guard let num = Int(item.id.split(separator: "_").last ?? "") else { return nil }
                    return (num, item)
                },
                uniquingKeysWith: { first, _ in first }
            )

            var importCountsByShow: [Int: Int] = [:]
            var uploadCountsByShow: [Int: Int] = [:]

            for lEp in localEpisodes {
                guard let uid = lEp.uniqueID, let showID = lEp.showID else { continue }
                if let rWatched = remoteEpMap[uid] {
                    if lEp.isWatched != rWatched {
                        importCountsByShow[showID, default: 0] += 1
                        impact.totalEpisodesToImport += 1
                    }
                } else if lEp.isWatched, changedSince(lEp.watchedDate ?? lEp.lastWatchedDate, watermark) {
                    // Absent from a watermarked fetch means "unchanged" — without the gate,
                    // every watched episode in the library reads as an upload.
                    uploadCountsByShow[showID, default: 0] += 1
                    impact.totalEpisodesToUpload += 1
                }
            }

            impact.episodesToImportShows = importCountsByShow.map { (showID, count) in
                let media = mediaByNumericID[showID]
                return ImpactEpisodeShow(
                    id: "tv_\(showID)",
                    title: media?.title ?? "Show #\(showID)",
                    posterURL: media?.effectiveCustomPosterURL ?? media?.posterURL,
                    episodeCount: count
                )
            }.sorted { $0.episodeCount > $1.episodeCount }

            impact.episodesToUploadShows = uploadCountsByShow.map { (showID, count) in
                let media = mediaByNumericID[showID]
                return ImpactEpisodeShow(
                    id: "tv_\(showID)",
                    title: media?.title ?? "Show #\(showID)",
                    posterURL: media?.effectiveCustomPosterURL ?? media?.posterURL,
                    episodeCount: count
                )
            }.sorted { $0.episodeCount > $1.episodeCount }

            // 3. Collections (rows + membership), so the sheet actually mentions them.
            // Unwatermarked, like the membership fetch below: this loop asks "is this
            // collection in the cloud?", and a watermarked response omits unchanged rows —
            // which reads as "missing" and listed every collection as an upload.
            let remoteCollections = try await fetchRemoteCollections(syncKey: syncKey)
            // Unwatermarked (it is only ~25 rows): the membership push tests "does the cloud
            // have this row?", and a watermarked response omits unchanged rows — which reads
            // the same as missing and re-pushed every membership on every sync.
            let remoteCollectionItems = try await fetchRemoteCollectionItems(syncKey: syncKey)
            let remoteCollectionByID = lowercaseKeyed(Dictionary(remoteCollections.map { ($0.collection_id, $0) }, uniquingKeysWith: { first, _ in first }))
            let remoteItemCounts = Dictionary(grouping: remoteCollectionItems.filter { !$0.is_deleted }, by: \.collection_id)
                .mapValues { $0.count }
            let localCollections = (try? modelContext.fetch(FetchDescriptor<MediaCollection>())) ?? []
            let localCollectionIDs = Set(localCollections.map { $0.id.uuidString.lowercased() })

            for local in localCollections {
                let impactItem = ImpactCollection(id: local.id.uuidString, name: local.name, itemCount: local.items.count)
                guard let remote = remoteCollectionByID[local.id.uuidString.lowercased()] else {
                    impact.collectionsToUpload.append(impactItem)
                    continue
                }
                let differs = local.name != remote.name
                    || local.systemImage != remote.system_image
                    || (local.notes ?? "") != (remote.notes ?? "")
                    || local.isPinned != remote.is_pinned
                    || local.completedItemIDs != remote.completed_item_ids
                    || (local.smartRulesData.flatMap { String(data: $0, encoding: .utf8) }) != remote.smart_rules
                let remoteTime = parseISO8601(remote.updated_at) ?? .distantPast
                if differs, (local.updatedAt ?? .distantPast) > remoteTime {
                    impact.collectionsToUpload.append(impactItem)
                }
            }
            for remote in remoteCollections where !remote.is_deleted {
                if !localCollectionIDs.contains(remote.collection_id.lowercased()) {
                    impact.collectionsToImport.append(
                        ImpactCollection(
                            id: remote.collection_id,
                            name: remote.name,
                            itemCount: remoteItemCounts[remote.collection_id] ?? 0
                        )
                    )
                }
            }

            // 4. Watch history: the preview only needs *how many* local rows the cloud is
            //    missing, and PostgREST will report that total without shipping a row. Listing
            //    every id meant 12 pages (~600 KB) of `user_watch_events` on each impact check
            //    to compute a number that is almost always zero. Counts are ~2 bytes each.
            let remoteCycleCount = try await fetchRemoteCount(endpoint: "user_watch_cycles", syncKey: syncKey)
            let remoteEventCount = try await fetchRemoteCount(endpoint: "user_watch_events", syncKey: syncKey)
            let localCycleCount = (try? modelContext.fetchCount(FetchDescriptor<WatchCycle>())) ?? 0
            let localEventCount = (try? modelContext.fetchCount(FetchDescriptor<WatchEvent>())) ?? 0
            impact.cyclesToUpload = max(0, localCycleCount - remoteCycleCount)
            impact.eventsToUpload = max(0, localEventCount - remoteEventCount)
        } catch {
            impact.errorDescription = error.localizedDescription
        }

        return impact
    }

    /// Backs up the entire local library (all titles and watched episodes) to Supabase in batches.
    func backupToCloud() async -> SyncSummary {
        guard !Self.supabaseURL.isEmpty else {
            return SyncSummary(errorDescription: "Missing Supabase Project URL")
        }
        guard !Self.supabaseAnonKey.isEmpty else {
            return SyncSummary(errorDescription: "Missing Supabase Anon/API Key")
        }
        let syncKey = Self.getOrGenerateSyncKey()
        guard !syncKey.isEmpty else {
            return SyncSummary(errorDescription: "Missing Sync Key")
        }

        var summary = SyncSummary()
        let now = Date().timeIntervalSince1970

        do {
            // Force push all media items (since: 0 pushes all items)
            summary.mediaPushed = try await pushMediaItems(syncKey: syncKey, since: 0)

            // Force push all watched episodes (since: 0 pushes all watched)
            summary.episodesPushed = try await pushEpisodes(syncKey: syncKey, since: 0)

            // Collections too — an empty remote map makes every local collection "missing"
            // and so gets pushed, and the same for its membership rows.
            summary.collectionsPushed = try await pushCollections(syncKey: syncKey, remoteById: [:])
            summary.collectionItemsPushed = try await pushCollectionItems(syncKey: syncKey, remote: [])

            // ...and the whole watch history (empty remote maps => everything is pushed).
            summary.cyclesPushed = try await pushWatchCycles(syncKey: syncKey, remoteById: [:])
            summary.eventsPushed = try await pushWatchEvents(syncKey: syncKey, remoteById: [:])

            try saveBeforeCheckpoint()
            UserDefaults.standard.set(now, forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
        } catch {
            summary.errorDescription = error.localizedDescription
            AppLogger.error("backupToCloud failed: \(error.localizedDescription)", logger: AppLogger.sync)
        }

        return summary
    }

    /// Selective Two-Way Sync with user-approved selections.
    func performSelectiveSync(
        approvedImportIDs: Set<String>,
        approvedUpdateIDs: Set<String>,
        approvedUploadIDs: Set<String>,
        syncEpisodes: Bool
    ) async -> SyncSummary {
        guard !Self.supabaseURL.isEmpty else {
            return SyncSummary(errorDescription: "Missing Supabase Project URL")
        }
        guard !Self.supabaseAnonKey.isEmpty else {
            return SyncSummary(errorDescription: "Missing Supabase Anon/API Key")
        }
        let syncKey = Self.getOrGenerateSyncKey()
        guard !syncKey.isEmpty else {
            return SyncSummary(errorDescription: "Missing Sync Key")
        }

        var summary = SyncSummary()
        let lastSyncTimestamp = UserDefaults.standard.double(forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
        // Incremental pulls: only ask for rows newer than the last sync's newest stamp.
        let watermark = UserDefaults.standard.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)
        let now = Date().timeIntervalSince1970

        do {
            // 1. Push approved local titles
            var descriptor = FetchDescriptor<MediaItem>()
            descriptor.propertiesToFetch = [
                \.id, \.typeValue, \.stateValue, \.tasteValue, \.customPosterURL,
                \.isSoftDeleted, \.lastInteractionDate, \.lastStateChangeDate, \.lastUpdated,
                \.dateAdded, \.themeColorHex, \.themeMutedColorHex, \.themeSecondaryColorHex
            ]
            syncStage = "fetch local media"
            let localItems = try modelContext.fetch(descriptor)
            // `date_added` is immutable, so a cloud row without one is a gap to fill rather
            // than a change to review — and a title that already exists remotely is never in
            // the "changed since last sync" upload set, so it would otherwise stay NULL there
            // forever. Backfill it silently so the other device can order "Recently Added".
            // Deliberately *not* watermarked: this is an existence test ("does the cloud hold a
            // date_added for this id?"). A watermarked response omits unchanged rows, and
            // "omitted" is indistinguishable from "missing" — which re-pushed the whole
            // library as needing a backfill.
            let remoteDateAdded = try await fetchRemoteDateAdded(syncKey: syncKey)
            let itemsToUpload = localItems.filter { item in
                approvedUploadIDs.contains(item.id) ||
                    (item.dateAdded != nil && remoteDateAdded[item.id] == nil)
            }
            if !itemsToUpload.isEmpty {
                summary.mediaPushed += try await postMediaRows(itemsToUpload, syncKey: syncKey)
            }

            // 2. Pull approved remote titles
            let allowedPullIDs = approvedImportIDs.union(approvedUpdateIDs)
            if !allowedPullIDs.isEmpty {
                summary.mediaPulled = try await pullMediaItems(syncKey: syncKey, filterIDs: allowedPullIDs, since: watermark)
            }

            // 3. Episodes sync
            if syncEpisodes {
                syncStage = "push episodes"
                summary.episodesPushed = try await pushEpisodes(syncKey: syncKey, since: lastSyncTimestamp)
                syncStage = "pull episodes"
                summary.episodesPulled = try await pullEpisodes(syncKey: syncKey, since: watermark)
            }

            // 4. Collections (rows + membership). The sheet has no per-collection approval —
            //    they're few and low-risk, so reconcile wholesale (newest wins). Without this
            //    the normal "Sync Now" flow never pushed collections at all.
            syncStage = "collections"
            let remoteCollections = try await fetchRemoteCollections(syncKey: syncKey, since: watermark)
            let remoteCollectionItems = try await fetchRemoteCollectionItems(syncKey: syncKey, since: watermark)
            summary.collectionsPushed = try await pushCollections(
                syncKey: syncKey,
                remoteById: Dictionary(remoteCollections.map { ($0.collection_id, $0) }, uniquingKeysWith: { first, _ in first })
            )
            summary.collectionsPulled = try await applyRemoteCollections(remoteCollections)
            summary.collectionItemsPushed = try await pushCollectionItems(syncKey: syncKey, remote: remoteCollectionItems)
            summary.collectionItemsPulled = try await applyRemoteCollectionItems(remoteCollectionItems)

            // 5. Watch history: the cycles that group a viewing plus the events that are the
            //    actual timeline, so rewatches and "when did I watch this" survive the trip.
            syncStage = "fetch watch history"
            let remoteCycles = try await fetchRemoteWatchCycles(syncKey: syncKey, since: watermark)
            let remoteEvents = try await fetchRemoteWatchEvents(syncKey: syncKey, since: watermark)
            syncStage = "push cycles"
            summary.cyclesPushed = try await pushWatchCycles(
                syncKey: syncKey,
                remoteById: Dictionary(remoteCycles.map { ($0.cycle_id, $0) }, uniquingKeysWith: { first, _ in first }),
                watermark: watermark
            )
            summary.cyclesPulled = try await applyRemoteWatchCycles(remoteCycles)
            syncStage = "push events"
            summary.eventsPushed = try await pushWatchEvents(
                syncKey: syncKey,
                remoteById: Dictionary(remoteEvents.map { ($0.event_id, $0) }, uniquingKeysWith: { first, _ in first }),
                watermark: watermark
            )
            summary.eventsPulled = try await applyRemoteWatchEvents(remoteEvents)
            drainOrphanedLedgerRows()
            syncStage = "save"

            // Persist the pulled rows FIRST. The watermark is the only record of how
            // far the next pull should look; advancing it past rows that were never
            // saved loses those rows permanently, with no retry. This used to write
            // both UserDefaults keys and then `try?` the save, so a failed save
            // silently skipped whatever had just been pulled.
            do {
                try saveBeforeCheckpoint()
            } catch {
                summary.errorDescription = "Could not save synced changes: \(error.localizedDescription)"
                AppLogger.error("Cloud sync save failed; watermark not advanced: \(error.localizedDescription)", logger: AppLogger.sync)
                return summary
            }
            UserDefaults.standard.set(now, forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
            // Advance the incremental pull watermark so the next sync only asks for changes.
            if let advanced = newWatermark {
                UserDefaults.standard.set(advanced, forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)
            }
        } catch {
            summary.errorDescription = "\(syncStage): \(error.localizedDescription)"
            AppLogger.error("performSelectiveSync failed at \(syncStage): \(error.localizedDescription)", logger: AppLogger.sync)
        }

        return summary
    }

    // MARK: - Media Items Push / Pull

    private struct RemoteMediaItem: Codable, SyncRow {
        var user_id: String
        var media_id: String
        var type: String
        var state: String
        var taste: String
        var custom_poster_url: String?
        var is_soft_deleted: Bool
        var last_interaction_date: String?
        var last_state_change_date: String?
        /// When the title joined the library. Unlike last_interaction_date it never moves, so
        /// the other device can order "Recently Added" by it (and adopt it for old rows).
        var date_added: String?
        /// The extracted poster palette. Derived, so it takes no part in any conflict — it rides
        /// along with the row.
        var theme_color_hex: String?
        var theme_muted_color_hex: String?
        var theme_secondary_color_hex: String?
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, media_id, type, state, taste, custom_poster_url, is_soft_deleted, last_interaction_date, last_state_change_date, date_added, theme_color_hex, theme_muted_color_hex, theme_secondary_color_hex, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(type, forKey: .type)
            try container.encode(state, forKey: .state)
            try container.encode(taste, forKey: .taste)
            // The poster is a rider, like the palette: a device holding none has nothing to say
            // about it, so the key is omitted rather than sent as `null`. An explicit null clears
            // the column — which is how one device erased a poster another had set, whenever it
            // pushed an edit without having received the poster first.
            //
            // A deliberate "reset to default" still has to travel, so it is sent as an empty
            // string: absent means "no opinion", `""` means "cleared", a URL means "this one".
            // `effectiveCustomPosterURL` folds absent and empty back into "no poster" for the UI.
            if let custom_poster_url {
                try container.encode(custom_poster_url, forKey: .custom_poster_url)
            }
            try container.encode(is_soft_deleted, forKey: .is_soft_deleted)
            try container.encode(last_interaction_date, forKey: .last_interaction_date)
            try container.encode(last_state_change_date, forKey: .last_state_change_date)
            try container.encode(date_added, forKey: .date_added)
            // All or nothing, and nothing rather than an explicit null.
            //
            // `encodeIfPresent` per field made rows disagree about their key set: a batch with one
            // title whose palette had been extracted and one whose had not sent two different object
            // shapes, and PostgREST rejects that with PGRST102 ("All object keys must match") — the
            // whole push failed with a 400, not just the unnamed rows. So a row carries all three
            // keys or none, and `pushMediaItems` posts the two shapes as separate batches.
            //
            // An explicit null still means "clear it", which is why rows without a palette send no
            // key at all: this device has nothing to say about the colour, not a value of empty.
            if theme_color_hex != nil || theme_muted_color_hex != nil || theme_secondary_color_hex != nil {
                try container.encode(theme_color_hex, forKey: .theme_color_hex)
                try container.encode(theme_muted_color_hex, forKey: .theme_muted_color_hex)
                try container.encode(theme_secondary_color_hex, forKey: .theme_secondary_color_hex)
            }
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private func pushMediaItems(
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
    private func postMediaRows(_ items: [MediaItem], syncKey: String) async throws -> Int {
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

    private func preloadMedia(ids: Set<String>) throws -> [String: MediaItem] {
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

    private func preloadEpisodes(ids: Set<String>) throws -> [String: TVEpisode] {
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

    /// Resolves the local media type for a cloud row.
    ///
    /// Cloud clients disagree on the spelling: this app writes `"TV Show"`, the
    /// Android client historically wrote `"TV"`, and hand-made rows sometimes use
    /// `"Series"`. Canonicalise instead of comparing strings.
    nonisolated static func mediaType(forRemoteType type: String, mediaID: String) -> MediaType {
        MediaItemData.canonicalMediaType(for: type, id: mediaID)
    }

    /// Whether a cloud row carries any value the local copy would adopt (or needs to push).
    ///
    /// Must stay in sync with the fields merged in `applyRemoteMedia` and posted by
    /// `postMediaRows`: state, canonical taste, soft-delete, poster, palette and `date_added`.
    /// Arguing about a missing optional key is deliberate — `nil` on either side means "no
    /// opinion", not "clear it".
    private func remoteMediaDiffers(_ local: MediaItem, from remote: RemoteMediaItem) -> Bool {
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
    private func applyRemoteMedia(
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
    private func pullMediaItems(syncKey: String, filterIDs: Set<String>? = nil, since: String? = nil) async throws -> Int {
        let remote = try await fetchRemoteMedia(syncKey: syncKey, since: since)
        return try await applyRemoteMedia(remote, filterIDs: filterIDs, force: true)
    }

    // MARK: - TV Episodes Push / Pull

    private struct RemoteEpisode: Codable, SyncRow {
        var user_id: String
        var episode_id: String
        var show_id: String
        var season_number: Int
        var episode_number: Int
        var is_watched: Bool
        var watched_date: String?
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, episode_id, show_id, season_number, episode_number, is_watched, watched_date, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(episode_id, forKey: .episode_id)
            try container.encode(show_id, forKey: .show_id)
            try container.encode(season_number, forKey: .season_number)
            try container.encode(episode_number, forKey: .episode_number)
            try container.encode(is_watched, forKey: .is_watched)
            try container.encode(watched_date, forKey: .watched_date)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private func pushEpisodes(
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

    /// Removes voided ledger rows whose title no longer exists locally. Their voids
    /// were pushed earlier in this sync, so the rows are redundant; keeping them
    /// would let dead media accumulate in stats and cycle queries.
    private func drainOrphanedLedgerRows() {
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
    private func applyRemoteEpisodes(_ remoteEpisodes: [RemoteEpisode], force: Bool = false) async throws -> Int {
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
    private func pullEpisodes(syncKey: String, since: String? = nil) async throws -> Int {
        let remote = try await fetchRemoteEpisodes(syncKey: syncKey, since: since)
        return try await applyRemoteEpisodes(remote, force: true)
    }

    // MARK: - Collections Push / Pull

    private struct RemoteCollection: Codable, SyncRow {
        var user_id: String
        var collection_id: String
        var name: String
        var system_image: String
        var notes: String?
        var is_pinned: Bool
        var is_smart: Bool
        var smart_rules: String?
        var completed_item_ids: [String]
        var is_deleted: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, collection_id, name, system_image, notes, is_pinned, is_smart, smart_rules, completed_item_ids, is_deleted, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Every key is encoded explicitly, including nulls. The synthesized encoder uses
            // encodeIfPresent for optionals, so a batch mixing rows with and without `notes`
            // sent inconsistent objects and PostgREST rejected it with PGRST102
            // ("All object keys must match"). RemoteMediaItem/RemoteEpisode do the same.
            try container.encode(user_id, forKey: .user_id)
            try container.encode(collection_id, forKey: .collection_id)
            try container.encode(name, forKey: .name)
            try container.encode(system_image, forKey: .system_image)
            try container.encode(notes, forKey: .notes)
            try container.encode(is_pinned, forKey: .is_pinned)
            try container.encode(is_smart, forKey: .is_smart)
            try container.encode(smart_rules, forKey: .smart_rules)
            try container.encode(completed_item_ids, forKey: .completed_item_ids)
            try container.encode(is_deleted, forKey: .is_deleted)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private struct RemoteCollectionItem: Codable, SyncRow {
        var user_id: String
        var collection_id: String
        var media_id: String
        var is_deleted: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, collection_id, media_id, is_deleted, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(collection_id, forKey: .collection_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(is_deleted, forKey: .is_deleted)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private func fetchRemoteCollections(syncKey: String, since: String? = nil) async throws -> [RemoteCollection] {
        let rows: [RemoteCollection] = try await fetchAllPages(
            endpoint: "user_collections",
            query: "select=*",
            syncKey: syncKey,
            since: since,
            tiebreaker: "collection_id"
        )
        noteWatermark(rows.compactMap { $0.updated_at }.max())
        return rows
    }

    private func fetchRemoteCollectionItems(syncKey: String, since: String? = nil) async throws -> [RemoteCollectionItem] {
        let rows: [RemoteCollectionItem] = try await fetchAllPages(
            endpoint: "user_collection_items",
            query: "select=*",
            syncKey: syncKey,
            since: since,
            tiebreaker: "collection_id,media_id"
        )
        noteWatermark(rows.compactMap { $0.updated_at }.max())
        return rows
    }

    private func pushCollections(syncKey: String, remoteById: [String: RemoteCollection]) async throws -> Int {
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

    private func applyRemoteCollections(_ remote: [RemoteCollection], force: Bool = false) async throws -> Int {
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

    /// Reconciles collection membership (the join table): upserts the local set, tombstones
    /// rows removed locally, and returns the number of rows pushed.
    private func pushCollectionItems(syncKey: String, remote: [RemoteCollectionItem]) async throws -> Int {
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

    private func applyRemoteCollectionItems(_ remote: [RemoteCollectionItem]) async throws -> Int {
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

    // MARK: - Watch History (cycles + events)

    private struct RemoteWatchCycle: Codable, SyncRow {
        var user_id: String
        var cycle_id: String
        var media_id: String
        var kind: String
        var started_at: String
        var completed_at: String?
        var state: String
        var is_rewatch: Bool
        var is_complete: Bool
        var scope_episode_ids: [String]
        var is_backfilled: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, cycle_id, media_id, kind, started_at, completed_at, state
            case is_rewatch, is_complete, scope_episode_ids, is_backfilled, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Every key explicit, including nulls: the synthesized encoder omits nil
            // optionals, and PostgREST rejects a batch with differing keys (PGRST102).
            try container.encode(user_id, forKey: .user_id)
            try container.encode(cycle_id, forKey: .cycle_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(kind, forKey: .kind)
            try container.encode(started_at, forKey: .started_at)
            try container.encode(completed_at, forKey: .completed_at)
            try container.encode(state, forKey: .state)
            try container.encode(is_rewatch, forKey: .is_rewatch)
            try container.encode(is_complete, forKey: .is_complete)
            try container.encode(scope_episode_ids, forKey: .scope_episode_ids)
            try container.encode(is_backfilled, forKey: .is_backfilled)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private struct RemoteWatchEvent: Codable, SyncRow {
        var user_id: String
        var event_id: String
        var cycle_id: String
        var media_id: String
        var episode_id: String?
        var watched_at: String
        var source: String
        var timezone_identifier: String?
        var runtime_minutes: Int?
        var voided_at: String?
        var deduplication_key: String
        var is_backfilled: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, event_id, cycle_id, media_id, episode_id, watched_at, source
            case timezone_identifier, runtime_minutes, voided_at, deduplication_key
            case is_backfilled, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(event_id, forKey: .event_id)
            try container.encode(cycle_id, forKey: .cycle_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(episode_id, forKey: .episode_id)
            try container.encode(watched_at, forKey: .watched_at)
            try container.encode(source, forKey: .source)
            try container.encode(timezone_identifier, forKey: .timezone_identifier)
            try container.encode(runtime_minutes, forKey: .runtime_minutes)
            try container.encode(voided_at, forKey: .voided_at)
            try container.encode(deduplication_key, forKey: .deduplication_key)
            try container.encode(is_backfilled, forKey: .is_backfilled)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    private func fetchRemoteWatchCycles(syncKey: String, since: String? = nil) async throws -> [RemoteWatchCycle] {
        let rows: [RemoteWatchCycle] = try await fetchAllPages(
            endpoint: "user_watch_cycles",
            query: "select=*",
            syncKey: syncKey,
            since: since,
            tiebreaker: "cycle_id"
        )
        noteWatermark(rows.compactMap { $0.updated_at }.max())
        return rows
    }

    private func fetchRemoteWatchEvents(syncKey: String, since: String? = nil) async throws -> [RemoteWatchEvent] {
        let rows: [RemoteWatchEvent] = try await fetchAllPages(
            endpoint: "user_watch_events",
            query: "select=*",
            syncKey: syncKey,
            since: since,
            tiebreaker: "event_id"
        )
        noteWatermark(rows.compactMap { $0.updated_at }.max())
        return rows
    }

    /// Cloud ids are UUID strings whose letter case depends on which client pushed the row —
    /// Swift's `uuidString` is uppercase, Kotlin's `UUID.toString()` lowercase — so every id
    /// comparison across the sync boundary has to be case-insensitive.
    private func lowercaseKeyed<Value>(_ remote: [String: Value]) -> [String: Value] {
        Dictionary(remote.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    /// True when [stamp] is newer than the incremental watermark — or when there is no
    /// watermark, i.e. the last sync was a full pull, where "absent remotely" really does mean
    /// "missing from the cloud".
    private func changedSince(_ stamp: Date?, _ watermark: String?) -> Bool {
        guard let stamp else { return false }
        guard let watermark, let since = parseISO8601(watermark) else { return true }
        return stamp > since
    }

    /// A cycle's "last meaningful change". `WatchCycle` has no modified timestamp of its own,
    /// but it only ever moves forward (started → completed), so `completedAt ?? startedAt`
    /// tracks it well enough to order pushes.
    private func cycleChangeTime(startedAt: Date, completedAt: Date?) -> Date {
        completedAt ?? startedAt
    }

    private func pushWatchCycles(syncKey: String, remoteById: [String: RemoteWatchCycle], watermark: String? = nil) async throws -> Int {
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

    private func pushWatchEvents(syncKey: String, remoteById: [String: RemoteWatchEvent], watermark: String? = nil) async throws -> Int {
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

    private func applyRemoteWatchCycles(_ remote: [RemoteWatchCycle]) async throws -> Int {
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

    private func applyRemoteWatchEvents(_ remote: [RemoteWatchEvent]) async throws -> Int {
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
    private func hasEquivalentEvent(mediaID: String, episodeID: String?, watchedAt: Date) -> Bool {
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

    // MARK: - PostgREST Networking Helpers

    /// Posts rows, halving the batch when PostgREST refuses it for inconsistent keys.
    ///
    /// PostgREST requires every object in one request to carry the same keys, and rejects the whole
    /// request with PGRST102 when they disagree — which one row with an optional field encoded
    /// differently is enough to do. Rather than trust that every payload builder is uniform, a
    /// rejected batch is split until the odd rows travel alone: a single object cannot disagree with
    /// itself, so this always terminates, and a sync that would have failed outright degrades to a
    /// few more requests.
    ///
    /// The split is logged with the endpoint, because the interesting part is *which* table was
    /// lying about its shape — the retry only makes the symptom disappear.
    private func postResilient<T: Encodable>(endpoint: String, syncKey: String, rows: [T]) async throws {
        guard !rows.isEmpty else { return }
        do {
            try await postRemote(endpoint: endpoint, syncKey: syncKey, body: rows)
        } catch APIError.requestFailedWithBody(let code, let body) {
            let isKeyMismatch = code == 400 && body.contains("PGRST102")
            guard isKeyMismatch, rows.count > 1 else { throw APIError.requestFailedWithBody(code, body) }
            AppLogger.error(
                "PGRST102 on \(endpoint) for a batch of \(rows.count); splitting to find the odd rows",
                logger: AppLogger.sync
            )
            let mid = rows.count / 2
            try await postResilient(endpoint: endpoint, syncKey: syncKey, rows: Array(rows[0..<mid]))
            try await postResilient(endpoint: endpoint, syncKey: syncKey, rows: Array(rows[mid...]))
        }
    }

    private func postRemote<T: Encodable>(endpoint: String, syncKey: String, body: T) async throws {        guard let url = URL(string: "\(Self.supabaseURL)/rest/v1/\(endpoint)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(Self.supabaseAnonKey)", forHTTPHeaderField: "Authorization")
        request.setValue(syncKey, forHTTPHeaderField: "x-sync-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Upsert mode: merge duplicates on primary key conflict. `return=minimal` keeps
        // PostgREST from echoing every upserted row back — a full backup would otherwise
        // download the whole library (events alone are ~5 MB) as a response body.
        request.setValue("resolution=merge-duplicates, return=minimal", forHTTPHeaderField: "Prefer")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await Self.session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown response"
            AppLogger.error("Supabase \(endpoint) returned HTTP \(http.statusCode): \(errorBody)", logger: AppLogger.sync)
            // Carry the body: PostgREST names the offending column/constraint, which is the
            // difference between a useful toast and a bare "400". The endpoint goes in front of it
            // because the body does not say which table it came from, and six of them are pushed.
            throw APIError.requestFailedWithBody(http.statusCode, "\(endpoint): \(errorBody)")
        }
    }

    private func sendRequest(url: URL, syncKey: String, method: String, range: String? = nil) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(Self.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(Self.supabaseAnonKey)", forHTTPHeaderField: "Authorization")
        request.setValue(syncKey, forHTTPHeaderField: "x-sync-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return try await Self.session.data(for: request)
    }

    /// GETs every page of a PostgREST endpoint.
    ///
    /// PostgREST caps an unpaginated response at 1000 rows, so a single GET silently
    /// truncated a library past that size — rows beyond the first page never synced.
    /// Newest server `updated_at` seen during this service's pulls, used to advance the
    /// incremental watermark. Server time, not the device clock.
    private var observedMaxUpdatedAt: String?
    private var hasSkippedUndecodableRows = false

    private func noteWatermark(_ stamp: String?) {
        guard let stamp, !stamp.isEmpty else { return }
        guard let current = observedMaxUpdatedAt else {
            observedMaxUpdatedAt = stamp
            return
        }
        // ISO strings can mix second-only and fractional forms (`...:00Z` and
        // `...:00.123Z`). Comparing strings puts `.` before `Z`, so the "maximum"
        // can be the older instant and rows get skipped. Compare dates.
        let newDate = parseISO8601(stamp)
        let currentDate = parseISO8601(current)
        if let newDate, let currentDate {
            if newDate > currentDate { observedMaxUpdatedAt = stamp }
        } else if stamp > current {
            observedMaxUpdatedAt = stamp
        }
    }

    /// The watermark to persist: the newest stamp seen, backed off slightly so a read racing an
    /// in-flight commit can't skip that row on the next pull. If any row could not be decoded,
    /// leave the checkpoint untouched so the bad row is retried instead of being lost.
    var newWatermark: String? {
        guard !hasSkippedUndecodableRows else { return nil }
        guard let newest = observedMaxUpdatedAt else { return nil }
        guard let date = parseISO8601(newest) else { return newest }
        return iso8601Formatter.string(from: date.addingTimeInterval(-5))
    }

    private func fetchPage<T: SyncRow>(
        endpoint: String,
        query: String,
        syncKey: String,
        since: String?,
        tiebreaker: String,
        offset: Int,
        pageSize: Int
    ) async throws -> (rows: [T], objectCount: Int) {
        var fullQuery = query
        // Stable total ordering prevents rows that share updated_at from
        // straddling pages and being duplicated or skipped.
        fullQuery += "&order=updated_at.asc,\(tiebreaker).asc"
        if let since, !since.isEmpty {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+")
            if let encoded = "gt.\(since)".addingPercentEncoding(withAllowedCharacters: allowed) {
                fullQuery += "&updated_at=\(encoded)"
            }
        }

        guard let url = URL(string: "\(Self.supabaseURL)/rest/v1/\(endpoint)?\(fullQuery)") else {
            throw APIError.invalidResponse
        }
        let (data, response) = try await sendRequest(
            url: url,
            syncKey: syncKey,
            method: "GET",
            range: "\(offset)-\(offset + pageSize - 1)"
        )
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.requestFailed(http.statusCode)
        }

        // Normal pages decode directly. Fall back to row-by-row decoding only
        // when needed so one malformed row does not discard the whole page.
        let page: [T]
        let objectCount: Int
        if let decoded = try? JSONDecoder().decode([T].self, from: data) {
            page = decoded
            objectCount = decoded.count
        } else {
            guard let objects = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw APIError.invalidResponse
            }
            objectCount = objects.count
            var decodedRows: [T] = []
            var undecodable = 0
            for object in objects {
                guard let rowData = try? JSONSerialization.data(withJSONObject: object),
                      let row = try? JSONDecoder().decode(T.self, from: rowData) else {
                    undecodable += 1
                    continue
                }
                decodedRows.append(row)
            }
            page = decodedRows
            if undecodable > 0 {
                hasSkippedUndecodableRows = true
                AppLogger.error(
                    "Cloud sync: skipped \(undecodable) of \(objectCount) undecodable \(endpoint) row(s) at offset \(offset); watermark will not advance",
                    logger: AppLogger.sync
                )
            }
        }

        let mine = page.filter { $0.user_id == syncKey }
        if mine.count != page.count {
            AppLogger.error(
                "Cloud sync: discarded \(page.count - mine.count) row(s) belonging to another tenant",
                logger: AppLogger.sync
            )
        }
        return (mine, objectCount)
    }

    private func fetchAllPages<T: SyncRow>(
        endpoint: String,
        query: String,
        syncKey: String,
        since: String? = nil,
        tiebreaker: String
    ) async throws -> [T] {
        var out: [T] = []
        var offset = 0
        let pageSize = 1000
        while true {
            let page: (rows: [T], objectCount: Int) = try await fetchPage(
                endpoint: endpoint,
                query: query,
                syncKey: syncKey,
                since: since,
                tiebreaker: tiebreaker,
                offset: offset,
                pageSize: pageSize
            )
            out.append(contentsOf: page.rows)
            if page.objectCount < pageSize { break }
            offset += page.objectCount
        }
        return out
    }

    private func fetchRemoteMediaMap(
        syncKey: String,
        since: String? = nil
    ) async throws -> [String: RemoteMediaItem] {
        var rows: [String: RemoteMediaItem] = [:]
        var offset = 0
        let pageSize = 1000
        while true {
            let page: (rows: [RemoteMediaItem], objectCount: Int) = try await fetchPage(
                endpoint: "user_media",
                query: "select=*",
                syncKey: syncKey,
                since: since,
                tiebreaker: "media_id",
                offset: offset,
                pageSize: pageSize
            )
            noteWatermark(page.rows.compactMap { $0.updated_at }.max())
            for row in page.rows { rows[row.media_id] = row }
            if page.objectCount < pageSize { break }
            offset += page.objectCount
        }
        return rows
    }

    private func fetchRemoteEpisodesMap(
        syncKey: String,
        since: String? = nil
    ) async throws -> [String: RemoteEpisode] {
        var rows: [String: RemoteEpisode] = [:]
        var offset = 0
        let pageSize = 1000
        while true {
            let page: (rows: [RemoteEpisode], objectCount: Int) = try await fetchPage(
                endpoint: "user_episodes",
                query: "select=*",
                syncKey: syncKey,
                since: since,
                tiebreaker: "episode_id",
                offset: offset,
                pageSize: pageSize
            )
            noteWatermark(page.rows.compactMap { $0.updated_at }.max())
            for row in page.rows { rows[row.episode_id] = row }
            if page.objectCount < pageSize { break }
            offset += page.objectCount
        }
        return rows
    }

    /// Total row count for a table without transferring any rows.
    ///
    /// `count=exact` makes PostgREST answer with `Content-Range: */<n>`; combined with
    /// `limit=0` the body is empty, so the whole call costs a couple of bytes instead of a
    /// full-table download. Used by the impact preview where only the total matters.
    private func fetchRemoteCount(endpoint: String, syncKey: String) async throws -> Int {
        guard let url = URL(string: "\(Self.supabaseURL)/rest/v1/\(endpoint)?select=user_id&limit=0") else {
            return 0
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(Self.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(Self.supabaseAnonKey)", forHTTPHeaderField: "Authorization")
        request.setValue(syncKey, forHTTPHeaderField: "x-sync-key")
        request.setValue("count=exact", forHTTPHeaderField: "Prefer")
        request.setValue("0-0", forHTTPHeaderField: "Range")
        let (_, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int($0) }) else {
            return 0
        }
        return total
    }

    /// `media_id` → `date_added` for every cloud row, so a sync can tell which local titles
    /// still need their added date backfilled.
    private struct RemoteMediaDateAdded: Codable, SyncRow {
        var user_id: String
        var media_id: String
        var date_added: String?
    }

    private func fetchRemoteDateAdded(syncKey: String, since: String? = nil) async throws -> [String: String] {
        let rows: [RemoteMediaDateAdded] = try await fetchAllPages(
            endpoint: "user_media",
            query: "select=media_id,date_added,user_id",
            syncKey: syncKey,
            since: since,
            tiebreaker: "media_id"
        )
        // Deliberately no watermark from this projection: it selects `date_added`, which is an
        // arbitrary past instant, not the row's server write time.
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            row.date_added.map { (row.media_id, $0) }
        })
    }

    private func fetchRemoteMedia(syncKey: String, since: String? = nil) async throws -> [RemoteMediaItem] {
        let rows = try await fetchRemoteMediaMap(syncKey: syncKey, since: since)
        return rows.values.sorted { $0.media_id < $1.media_id }
    }

    private func fetchRemoteEpisodes(syncKey: String, since: String? = nil) async throws -> [RemoteEpisode] {
        let rows = try await fetchRemoteEpisodesMap(syncKey: syncKey, since: since)
        return rows.values.sorted { $0.episode_id < $1.episode_id }
    }
}

/// Timestamp rules shared by every conflict decision in the sync.
enum SyncTimestamps {
    /// An edit cannot postdate the write that carried it, so a future stamp is a bad clock rather
    /// than a real edit. Android used to format timestamps from local wall-clock time and label
    /// them UTC, which stamped this Mac's counterpart rows hours ahead: they looked permanently
    /// newer, a later edit here could never win, and the bogus value was re-pushed every sync.
    /// The server clamps on write as well; this bounds whatever is already stored locally.
    static func clampToNow(_ date: Date, now: Date = Date()) -> Date {
        min(date, now)
    }

    /// Whether two timestamps describe the same viewing.
    ///
    /// A single watch logged from two devices can differ by a clock offset — up to a device's
    /// timezone — which may push one copy across midnight, so a local calendar-day comparison
    /// splits them. Same UTC day or within `sameWatchWindow` counts as one watch; a deliberate
    /// rewatch is a day or more apart and stays distinct.
    static let sameWatchWindow: TimeInterval = 12 * 3600

    static func isSameWatch(_ a: Date, _ b: Date) -> Bool {
        if abs(a.timeIntervalSince(b)) <= sameWatchWindow { return true }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return utc.isDate(a, inSameDayAs: b)
    }

    /// Whether two stamps differ by more than a second.
    ///
    /// Wire stamps carry millisecond-to-microsecond precision depending on which writer produced
    /// them, so equality has to tolerate the rounding rather than compare numbers exactly. A nil
    /// against a real date counts as a difference.
    static let editTimeTolerance: TimeInterval = 1

    static func editTimesDiffer(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) > editTimeTolerance
        default: return true
        }
    }

    /// Whether a pulled episode row differs from the local one in a way worth applying.
    ///
    /// A corrected watch *date* counts, not just the watched flag. The date drives "watched this
    /// year", streaks and the year review, and it used to be editable only on the device that made
    /// the change: everywhere else the projection was updated but the ledger kept the old time, so
    /// the correction never showed up.
    static func episodeNeedsUpdate(
        isWatched: Bool,
        remoteIsWatched: Bool,
        watchedDate: Date?,
        remoteWatchedDate: Date?
    ) -> Bool {
        guard isWatched == remoteIsWatched else { return true }
        guard isWatched else { return false }
        return editTimesDiffer(watchedDate, remoteWatchedDate)
    }

    /// The cloud row's edit time: its user-edit stamp, falling back to the server write time for
    /// rows written before clients sent one.
    ///
    /// Not `updated_at` alone — that's the row's *write* time, so a metadata backfill or a
    /// soft-delete would outrank a genuine edit made on this device. Android has compared edit
    /// times on both sides all along; this is the Mac catching up.
    static func remoteEditTime(lastInteraction: Date?, updatedAt: Date?, now: Date = Date()) -> Date {
        // An edit cannot postdate the write that carried it, so when the two disagree the write
        // time is the better evidence. A device with a fast clock used to stamp its rows hours
        // ahead, which made them permanently newer; bounding to `now` only bounds it, while the
        // write time restores the real ordering (and keeps per-row granularity when several rows
        // share one batch push).
        let candidate: Date
        if let lastInteraction, let updatedAt {
            candidate = min(lastInteraction, updatedAt)
        } else {
            candidate = lastInteraction ?? updatedAt ?? .distantPast
        }
        return clampToNow(candidate, now: now)
    }
}

/// The instant a local row was last *edited by the user*, used to resolve sync conflicts
/// (last-writer-wins). Mirrors Android's `lastInteractionDate` comparison.
///
/// `lastUpdated` is deliberately excluded: it's the metadata/cache-refresh stamp, so a
/// background refresh would otherwise make the row look freshly edited and win every
/// conflict against a genuine change made on the other device.
extension MediaItem {
    var syncEditTime: Date {
        SyncTimestamps.clampToNow(lastInteractionDate ?? lastStateChangeDate ?? .distantPast)
    }
}

private extension TVEpisode {
    var syncEditTime: Date {
        watchedDate ?? lastWatchedDate ?? .distantPast
    }
}
