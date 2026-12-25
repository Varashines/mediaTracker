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
protocol SyncRow: Decodable {
    var user_id: String { get }
}

@ModelActor
actor CloudSyncService {
    static var supabaseURL: String {
        let raw = PreferenceStore.shared.string(AppPreference.cloudSyncURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Never send sync/anon keys over cleartext HTTP.
        guard raw.lowercased().hasPrefix("https://"), let url = URL(string: raw), url.host != nil else {
            return ""
        }
        return raw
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

    let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    let fallbackISO8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    func parseISO8601(_ string: String?) -> Date? {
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

    /// Resolves the local media type for a cloud row.
    ///
    /// Cloud clients disagree on the spelling: this app writes `"TV Show"`, the
    /// Android client historically wrote `"TV"`, and hand-made rows sometimes use
    /// `"Series"`. Canonicalise instead of comparing strings.
    nonisolated static func mediaType(forRemoteType type: String, mediaID: String) -> MediaType {
        MediaItemData.canonicalMediaType(for: type, id: mediaID)
    }

    /// Newest server `updated_at` seen during this service's pulls, used to advance the
    /// incremental watermark. Server time, not the device clock.
    var observedMaxUpdatedAt: String?
    var hasSkippedUndecodableRows = false
}
