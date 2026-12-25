import Foundation
import SwiftData

// MARK: - Transport (PostgREST, watermarks, timestamps)
extension CloudSyncService {
    func fetchRemoteCollections(syncKey: String, since: String? = nil) async throws -> [RemoteCollection] {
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

    func fetchRemoteCollectionItems(syncKey: String, since: String? = nil) async throws -> [RemoteCollectionItem] {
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

    func fetchRemoteWatchCycles(syncKey: String, since: String? = nil) async throws -> [RemoteWatchCycle] {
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

    func fetchRemoteWatchEvents(syncKey: String, since: String? = nil) async throws -> [RemoteWatchEvent] {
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
    func lowercaseKeyed<Value>(_ remote: [String: Value]) -> [String: Value] {
        Dictionary(remote.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    /// True when [stamp] is newer than the incremental watermark — or when there is no
    /// watermark, i.e. the last sync was a full pull, where "absent remotely" really does mean
    /// "missing from the cloud".
    func changedSince(_ stamp: Date?, _ watermark: String?) -> Bool {
        guard let stamp else { return false }
        guard let watermark, let since = parseISO8601(watermark) else { return true }
        return stamp > since
    }

    /// A cycle's "last meaningful change". `WatchCycle` has no modified timestamp of its own,
    /// but it only ever moves forward (started → completed), so `completedAt ?? startedAt`
    /// tracks it well enough to order pushes.
    func cycleChangeTime(startedAt: Date, completedAt: Date?) -> Date {
        completedAt ?? startedAt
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
    func postResilient<T: Encodable>(endpoint: String, syncKey: String, rows: [T]) async throws {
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

    func postRemote<T: Encodable>(endpoint: String, syncKey: String, body: T) async throws {        guard let url = URL(string: "\(Self.supabaseURL)/rest/v1/\(endpoint)") else { return }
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
            AppLogger.error("Supabase \(endpoint) returned HTTP \(http.statusCode) (\(errorBody.utf8.count) byte body omitted from logs)", logger: AppLogger.sync)
            // Carry the body: PostgREST names the offending column/constraint, which is the
            // difference between a useful toast and a bare "400". The endpoint goes in front of it
            // because the body does not say which table it came from, and six of them are pushed.
            throw APIError.requestFailedWithBody(http.statusCode, "\(endpoint): \(errorBody)")
        }
    }

    func sendRequest(url: URL, syncKey: String, method: String, range: String? = nil) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(Self.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(Self.supabaseAnonKey)", forHTTPHeaderField: "Authorization")
        request.setValue(syncKey, forHTTPHeaderField: "x-sync-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return try await Self.session.data(for: request)
    }

    func noteWatermark(_ stamp: String?) {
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

    /// GETs every page of a PostgREST endpoint.
    ///
    /// PostgREST caps an unpaginated response at 1000 rows, so a single GET silently
    /// truncated a library past that size — rows beyond the first page never synced.
    func fetchPage<T: SyncRow>(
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

    func fetchAllPages<T: SyncRow>(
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

    func fetchRemoteMediaMap(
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

    func fetchRemoteEpisodesMap(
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
    func fetchRemoteCount(endpoint: String, syncKey: String) async throws -> Int {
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

    func fetchRemoteDateAdded(syncKey: String, since: String? = nil) async throws -> [String: String] {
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

    func fetchRemoteMedia(syncKey: String, since: String? = nil) async throws -> [RemoteMediaItem] {
        let rows = try await fetchRemoteMediaMap(syncKey: syncKey, since: since)
        return rows.values.sorted { $0.media_id < $1.media_id }
    }

    func fetchRemoteEpisodes(syncKey: String, since: String? = nil) async throws -> [RemoteEpisode] {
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

extension TVEpisode {
    var syncEditTime: Date {
        watchedDate ?? lastWatchedDate ?? .distantPast
    }
}

