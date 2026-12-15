import Foundation
import SwiftData

// MARK: - Impact preview (dry run)
extension CloudSyncService {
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
}
