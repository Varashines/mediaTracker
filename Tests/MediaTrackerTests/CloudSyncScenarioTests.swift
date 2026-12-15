import XCTest
import SwiftData
@testable import MediaTracker

/// End-to-end sync scenarios: a real `CloudSyncService` against a stub PostgREST, so the whole
/// path — fetch, reconcile, apply, push — runs offline.
///
/// These pin the behaviours that have actually broken in this app, rather than the happy path:
/// conflicts decided on the user-edit time, the incremental watermark, the taste spelling the
/// other app writes, one watch logged twice, and corrections that have to travel to the ledger
/// as well as the projection.
final class CloudSyncScenarioTests: MTTestCase {

    // MARK: - Stub transport

    /// Minimal PostgREST. GETs answer from `tables` (honouring `updated_at=gt.`), POSTs upsert
    /// into them, and every request is recorded so a scenario can assert what was sent.
    final class StubPostgREST {
        struct Recorded {
            let method: String
            let table: String
            let query: String
            let body: [[String: Any]]
        }

        var tables: [String: [[String: Any]]] = [:]
        private(set) var recorded: [Recorded] = []
        var malformedGETTables = Set<String>()
        var failingGETStatuses: [String: Int] = [:]

        /// Primary key column(s) per table, used to upsert.
        private let keys: [String: [String]] = [
            "user_media": ["media_id"],
            "user_episodes": ["episode_id"],
            "user_collections": ["collection_id"],
            "user_collection_items": ["collection_id", "media_id"],
            "user_watch_cycles": ["cycle_id"],
            "user_watch_events": ["event_id"]
        ]

        func posts(to table: String) -> [Recorded] { recorded.filter { $0.method == "POST" && $0.table == table } }
        func gets(of table: String) -> [Recorded] { recorded.filter { $0.method == "GET" && $0.table == table } }

        func respond(to request: URLRequest) throws -> (HTTPURLResponse, Data?) {
            let url = request.url!
            let table = url.pathComponents.last ?? ""
            let query = url.query?.removingPercentEncoding ?? ""
            let method = request.httpMethod ?? "GET"

            var body: [[String: Any]] = []
            if let data = request.httpBody ?? request.httpBodyStream.flatMap(Self.readAll) {
                body = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
            }
            recorded.append(Recorded(method: method, table: table, query: query, body: body))

            func http(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
                HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            }

            if method == "GET" {
                if malformedGETTables.contains(table) {
                    return (http(200), Data("{\"not\":\"an array\"}".utf8))
                }
                if let status = failingGETStatuses[table] {
                    return (http(status), Data("server failure".utf8))
                }
            }

            if method == "POST" {
                upsert(table: table, rows: body)
                // `Prefer: return=minimal` — the client only checks the status code.
                return (http(201, ["Content-Location": "/\(table)"]), nil)
            }

            var rows = tables[table] ?? []

            // `count=exact` + `limit=0`: PostgREST reports the total in Content-Range.
            if request.value(forHTTPHeaderField: "Prefer")?.contains("count=exact") == true {
                return (http(200, ["Content-Range": "*/\(rows.count)"]), Data("[]".utf8))
            }

            if let gt = Self.value(of: "updated_at", in: query, prefix: "gt.") {
                rows = rows.filter { ($0["updated_at"] as? String).map { $0 > gt } ?? false }
            }
            let data = try JSONSerialization.data(withJSONObject: rows)
            let range = rows.isEmpty ? "*/0" : "0-\(rows.count - 1)/*"
            return (http(200, ["Content-Range": range]), data)
        }

        private func upsert(table: String, rows: [[String: Any]]) {
            guard let keys = keys[table] else { return }
            var existing = tables[table] ?? []
            for row in rows {
                let matches: ([String: Any]) -> Bool = { candidate in
                    keys.allSatisfy { candidate[$0] as? String == row[$0] as? String }
                }
                if let index = existing.firstIndex(where: matches) {
                    existing[index] = row
                } else {
                    existing.append(row)
                }
            }
            tables[table] = existing
        }

        private static func value(of key: String, in query: String, prefix: String) -> String? {
            for part in query.split(separator: "&") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2, pair[0] == key, pair[1].hasPrefix(prefix) else { continue }
                // `gt.<stamp>` — the stamp itself may contain `=`, so take the remainder whole.
                return String(pair[1].dropFirst(prefix.count))
            }
            return nil
        }

        private static func readAll(_ stream: InputStream) -> Data? {
            stream.open()
            defer { stream.close() }
            var data = Data()
            let size = 4096
            var buffer = [UInt8](repeating: 0, count: size)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: size)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }
    }

    // MARK: - Fixture

    private nonisolated(unsafe) var container: ModelContainer!
    private nonisolated(unsafe) var stub: StubPostgREST!

    /// Fractional seconds, to match what the client pushes — the stub filters `updated_at=gt.`
    /// by string comparison, so the formats have to agree.
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private var schema: Schema {
        Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self,
            WatchCycle.self, WatchEvent.self
        ])
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        UserDefaults.standard.set("https://stub.supabase.test", forKey: UserDefaultsKeys.cloudSyncURL.rawValue)
        UserDefaults.standard.set("stub-anon-key", forKey: UserDefaultsKeys.cloudSyncAnonKey.rawValue)
        UserDefaults.standard.set("mt_sync_scenarios", forKey: UserDefaultsKeys.cloudSyncKey.rawValue)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)

        stub = StubPostgREST()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        CloudSyncService.session = URLSession(configuration: configuration)
        MockURLProtocol.requestHandler = { [stub] request in try stub!.respond(to: request) }

        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }

    override func tearDownWithError() throws {
        MockURLProtocol.requestHandler = nil
        CloudSyncService.session = .shared
        // Remove everything setUp wrote. Leaving the endpoint and keys behind makes
        // later suites believe cloud sync is configured, and leaving the timestamps
        // behind changes the conflict decisions of the next sync that runs.
        for key in [
            UserDefaultsKeys.cloudSyncURL.rawValue,
            UserDefaultsKeys.cloudSyncAnonKey.rawValue,
            UserDefaultsKeys.cloudSyncKey.rawValue,
            UserDefaultsKeys.cloudSyncWatermark.rawValue,
            UserDefaultsKeys.cloudSyncLastTimestamp.rawValue
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func stamp(_ offset: TimeInterval) -> String {
        iso.string(from: Date().addingTimeInterval(offset))
    }

    /// Declares the sync state the impact calculation reads.
    ///
    /// It needs **both** halves: the pull watermark, and `cloudSyncLastTimestamp` — the latter
    /// decides whether a locally-edited row is offered as an upload
    /// (`CloudSyncService.swift:244`). These tests used to set only the watermark and let the
    /// timestamp come from whatever an earlier run had persisted, so they passed or failed
    /// depending on machine state rather than on the behaviour under test.
    private func setWatermark(_ offset: TimeInterval) {
        let instant = Date().addingTimeInterval(offset)
        UserDefaults.standard.set(iso.string(from: instant), forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)
        UserDefaults.standard.set(instant.timeIntervalSince1970, forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
    }

    /// A media row as PostgREST returns it.
    private func cloudMedia(
        _ id: String,
        title: String = "T",
        type: String = "Movie",
        state: String = "Active",
        taste: String = "None",
        lastInteraction: String,
        updatedAt: String,
        softDeleted: Bool = false,
        dateAdded: String? = nil
    ) -> [String: Any] {
        var row: [String: Any] = [
            "user_id": "mt_sync_scenarios",
            "media_id": id,
            "type": type,
            "state": state,
            "taste": taste,
            "custom_poster_url": NSNull(),
            "is_soft_deleted": softDeleted,
            "last_interaction_date": lastInteraction,
            "last_state_change_date": lastInteraction,
            "updated_at": updatedAt
        ]
        row["date_added"] = dateAdded ?? NSNull()
        return row
    }

    @discardableResult
    @MainActor
    private func localMedia(id: String, state: MediaState = .active, tasteValue: String = "None",
                            lastInteraction: Date, dateAdded: Date? = nil) -> MediaItem {
        let item = MediaItem(id: id, title: "T", overview: "", type: .movie)
        item.stateValue = state.rawValue
        item.tasteValue = tasteValue
        item.lastInteractionDate = lastInteraction
        item.dateAdded = dateAdded
        container.mainContext.insert(item)
        return item
    }

    /// An episode only links to its show by `showID`; there is no relationship to insert.
    @MainActor
    private func localEpisode(showID: Int, season: Int, episode: Int,
                              watchedAt: Date) -> TVEpisode {
        let row = TVEpisode(
            episodeNumber: episode,
            seasonNumber: season,
            name: "E\(episode)",
            overview: "",
            isWatched: true,
            showID: showID
        )
        row.watchedDate = watchedAt
        container.mainContext.insert(row)
        return row
    }

    @MainActor
    private func impact() async -> CloudSyncService.SyncImpact {
        await CloudSyncService(modelContainer: container).calculateSyncImpact()
    }

    @discardableResult
    @MainActor
    private func sync(approving pulls: Set<String> = [], uploading: Set<String> = []) async -> CloudSyncService.SyncSummary {
        let summary = await CloudSyncService(modelContainer: container).performSelectiveSync(
            approvedImportIDs: pulls,
            approvedUpdateIDs: pulls,
            approvedUploadIDs: uploading,
            syncEpisodes: true
        )
        XCTAssertNil(summary.errorDescription, "Sync must succeed before asserting pulled state: \(summary.errorDescription ?? "")")
        return summary
    }

    @MainActor
    private func save() throws { try container.mainContext.save() }

    /// The service applies changes through its own `ModelContext`, so objects held by the test are
    /// stale afterwards — assertions read the store through a fresh context.
    @MainActor
    private func fresh<T: PersistentModel>(_ type: T.Type, where predicate: Predicate<T>) throws -> T? {
        try ModelContext(container).fetch(FetchDescriptor<T>(predicate: predicate)).first
    }

    // MARK: - Watermark

    /// The whole point of the watermark: a library that has not changed costs nothing to sync.
    @MainActor
    func testUnchangedLibraryHasNothingToDo() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200),
                   dateAdded: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [cloudMedia(
            "movie_1",
            lastInteraction: stamp(-7200),
            updatedAt: stamp(-7200),
            dateAdded: stamp(-7200)
        )]
        setWatermark(-3600)   // newer than the row, so the fetch omits it

        let result = await impact()

        XCTAssertFalse(result.hasChanges, "a row edited before the watermark is not a change")
        XCTAssertTrue(stub.posts(to: "user_media").isEmpty, "nothing to push")
    }

    // MARK: - Media conflicts

    @MainActor
    func testNewerRemoteEditIsAnIncomingUpdate() async throws {
        localMedia(id: "movie_1", state: .active, lastInteraction: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [cloudMedia("movie_1", state: "Completed",
                                                lastInteraction: stamp(-60), updatedAt: stamp(-60))]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpdate.map(\.id), ["movie_1"], "the newer cloud edit wins")
        XCTAssertTrue(result.titlesToUpload.isEmpty)
    }

    @MainActor
    func testNewerLocalEditIsAnUpload() async throws {
        localMedia(id: "movie_1", state: .completed, lastInteraction: Date().addingTimeInterval(-30))
        try save()
        stub.tables["user_media"] = [cloudMedia("movie_1", state: "Active",
                                                lastInteraction: stamp(-3600), updatedAt: stamp(-3600))]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpload.map(\.id), ["movie_1"], "this device edited last")
        XCTAssertTrue(result.titlesToUpdate.isEmpty)
    }

    /// Android used to write "Loved" where this app writes "Love". That is the same rating, not a
    /// conflict — it used to be reported as one, and the row then flipped back and forth.
    @MainActor
    func testLegacyTasteSpellingIsNotAConflict() async throws {
        localMedia(id: "movie_1", state: .active, tasteValue: "Loved",
                   lastInteraction: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [cloudMedia("movie_1", taste: "Love",
                                                lastInteraction: stamp(-60), updatedAt: stamp(-60))]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertTrue(result.titlesToUpdate.isEmpty, "canonically equal taste is not a difference")
        XCTAssertTrue(result.titlesToUpload.isEmpty)
        XCTAssertFalse(result.hasChanges)
    }

    /// The failure that stuck a title: a device whose clock ran fast stamped it hours ahead, so
    /// every later edit made here looked older and lost. Bounded, the local edit wins again.
    @MainActor
    func testAFutureStampedRowDoesNotOutrankALaterLocalEdit() async throws {
        localMedia(id: "movie_1", state: .completed, lastInteraction: Date())
        try save()
        stub.tables["user_media"] = [cloudMedia(
            "movie_1",
            state: "Active",
            lastInteraction: stamp(4 * 3600),    // bad clock, four hours ahead
            updatedAt: stamp(-60)                // …but written a minute ago
        )]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpload.map(\.id), ["movie_1"], "the real later edit wins")
        XCTAssertTrue(result.titlesToUpdate.isEmpty)
    }

    @MainActor
    func testASoftDeleteInTheCloudPropagates() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [cloudMedia("movie_1", lastInteraction: stamp(-60),
                                                updatedAt: stamp(-60), softDeleted: true)]
        setWatermark(-7200)

        await sync(approving: ["movie_1"])

        let stored = try fresh(MediaItem.self, where: #Predicate { $0.id == "movie_1" })
        XCTAssertEqual(stored?.isSoftDeleted, true, "a delete made elsewhere has to arrive here too")
    }

    // MARK: - Ledger

    /// The duplicate that showed one episode on two days: the same watch, recorded here under the
    /// legacy episode id and pulled back under the canonical one, stamped 5½ hours apart.
    @MainActor
    func testADuplicateWatchIsNotLoggedTwice() async throws {
        _ = localEpisode(showID: 293610, season: 1, episode: 3,
                         watchedAt: Date().addingTimeInterval(-7200))
        let localCycleID = UUID()
        container.mainContext.insert(WatchCycle(
            id: localCycleID, mediaID: "tv_293610", kind: .tvShow,
            startedAt: Date().addingTimeInterval(-7200)
        ))
        container.mainContext.insert(WatchEvent(
            cycleID: localCycleID, mediaID: "tv_293610", episodeID: "293610_1_3",
            watchedAt: Date().addingTimeInterval(-7200), source: .automatic,
            deduplicationKey: "k"
        ))
        try save()

        let cycle = UUID().uuidString
        stub.tables["user_watch_cycles"] = [[
            "user_id": "mt_sync_scenarios", "cycle_id": cycle, "media_id": "tv_293610",
            "kind": "tvShow", "started_at": stamp(-7200), "completed_at": NSNull(),
            "state": "active", "is_rewatch": false, "is_complete": false,
            "scope_episode_ids": [], "is_backfilled": false, "updated_at": stamp(-60)
        ]]
        stub.tables["user_watch_events"] = [[
            "user_id": "mt_sync_scenarios", "event_id": UUID().uuidString, "cycle_id": cycle,
            "media_id": "tv_293610", "episode_id": "tv_293610_s1_e3",   // canonical spelling
            "watched_at": stamp(-7200 + 5.5 * 3600),                    // …and 5½ hours ahead
            "source": "manual", "timezone_identifier": NSNull(),
            "runtime_minutes": NSNull(), "voided_at": NSNull(),
            "deduplication_key": "k", "is_backfilled": false, "updated_at": stamp(-60)
        ]]

        await sync()

        let events = try ModelContext(container).fetch(FetchDescriptor<WatchEvent>())
        let forEpisode = events.filter { $0.episodeID == "293610_1_3" || $0.episodeID == "tv_293610_s1_e3" }
        XCTAssertEqual(forEpisode.count, 1, "one viewing, one event")
    }

    @MainActor
    func testAVoidedRemoteEventIsVoidedLocally() async throws {
        _ = localEpisode(showID: 293610, season: 1, episode: 3,
                         watchedAt: Date().addingTimeInterval(-7200))
        let eventID = UUID()
        let localCycleID = UUID()
        container.mainContext.insert(WatchCycle(
            id: localCycleID, mediaID: "tv_293610", kind: .tvShow,
            startedAt: Date().addingTimeInterval(-7200)
        ))
        container.mainContext.insert(WatchEvent(
            id: eventID, cycleID: localCycleID, mediaID: "tv_293610", episodeID: "293610_1_3",
            watchedAt: Date().addingTimeInterval(-7200), source: .manual,
            deduplicationKey: "k"
        ))
        try save()

        let cycle = UUID().uuidString
        stub.tables["user_watch_cycles"] = [[
            "user_id": "mt_sync_scenarios", "cycle_id": cycle, "media_id": "tv_293610",
            "kind": "tvShow", "started_at": stamp(-7200), "completed_at": NSNull(),
            "state": "active", "is_rewatch": false, "is_complete": false,
            "scope_episode_ids": [], "is_backfilled": false, "updated_at": stamp(-60)
        ]]
        stub.tables["user_watch_events"] = [[
            "user_id": "mt_sync_scenarios", "event_id": eventID.uuidString, "cycle_id": cycle,
            "media_id": "tv_293610", "episode_id": "293610_1_3",
            "watched_at": stamp(-7200), "source": "manual", "timezone_identifier": NSNull(),
            "runtime_minutes": NSNull(), "voided_at": stamp(-30),   // voided upstream
            "deduplication_key": "k", "is_backfilled": false, "updated_at": stamp(-30)
        ]]

        await sync()

        let events = try ModelContext(container).fetch(FetchDescriptor<WatchEvent>())
        XCTAssertNotNil(events.first(where: { $0.id == eventID })?.voidedAt, "the void has to arrive")
    }

    /// A date correction used to update the episode projection only — and the year review reads
    /// the ledger, so the corrected time never showed up.
    @MainActor
    func testACorrectedEpisodeDateReachesProjectionAndLedger() async throws {
        let old = Date().addingTimeInterval(-86_400)
        let corrected = old.addingTimeInterval(3600)
        _ = localEpisode(showID: 293610, season: 1, episode: 3, watchedAt: old)
        let localCycleID = UUID()
        container.mainContext.insert(WatchCycle(
            id: localCycleID, mediaID: "tv_293610", kind: .tvShow, startedAt: old
        ))
        container.mainContext.insert(WatchEvent(
            cycleID: localCycleID, mediaID: "tv_293610", episodeID: "293610_1_3",
            watchedAt: old, source: .manual, deduplicationKey: "k"
        ))
        try save()

        stub.tables["user_episodes"] = [[
            "user_id": "mt_sync_scenarios", "episode_id": "293610_1_3", "show_id": "tv_293610",
            "season_number": 1, "episode_number": 3, "is_watched": true,
            "watched_date": iso.string(from: corrected), "updated_at": stamp(-30)
        ]]
        setWatermark(-7200)

        await sync()

        let storedEpisode = try fresh(TVEpisode.self, where: #Predicate { $0.uniqueID == "293610_1_3" })
        XCTAssertEqual(storedEpisode?.watchedDate?.timeIntervalSince1970 ?? 0,
                       corrected.timeIntervalSince1970, accuracy: 1.0,
                       "the projection follows the cloud")
        // Events are immutable: the correction voids the old row and inserts a new
        // one, so the Year in Review reads the active occurrence.
        let events = try ModelContext(container).fetch(FetchDescriptor<WatchEvent>())
        let episodeEvents = events.filter { $0.episodeID == "293610_1_3" }
        let active = episodeEvents.filter(\.isActive)
        XCTAssertEqual(active.count, 1, "exactly one active occurrence after a correction")
        XCTAssertEqual(active.first?.watchedAt.timeIntervalSince1970 ?? 0,
                       corrected.timeIntervalSince1970, accuracy: 1.0,
                       "the active ledger row carries the corrected date")
        XCTAssertTrue(episodeEvents.contains { $0.voidedAt != nil },
                      "the superseded occurrence is voided, not mutated")
    }

    /// The sync key is the tenant secret. It used to be sent as `user_id=eq.<key>` in every
    /// request URL, which put it into proxy logs, PostgREST access logs and the on-disk
    /// `URLCache`. PostgREST scopes rows by the `x-sync-key` header through RLS, and the
    /// client re-checks the tenant after decoding.
    @MainActor
    func testSyncKeyNeverTravelsInRequestURLs() async throws {
        localMedia(id: "movie_1", state: .active, lastInteraction: Date())
        try save()
        stub.tables["user_media"] = [cloudMedia(
            "movie_1", taste: "Love", lastInteraction: stamp(-60), updatedAt: stamp(-60)
        )]
        setWatermark(-7200)

        _ = await impact()
        _ = await sync()

        XCTAssertFalse(stub.recorded.isEmpty, "the run must have made requests")
        for request in stub.recorded {
            XCTAssertFalse(
                request.query.contains("mt_sync_scenarios"),
                "sync key leaked into a URL: \(request.table)?\(request.query)"
            )
            XCTAssertFalse(
                request.query.contains("user_id=eq."),
                "the tenant filter belongs in the header, not the URL: \(request.query)"
            )
        }
    }

    /// One malformed row used to turn the whole page into `[]`, which ended pagination — every
    /// remaining row was dropped and the watermark still advanced past them.
    @MainActor
    func testMalformedRowDoesNotDiscardTheRestOfThePage() async throws {
        stub.tables["user_media"] = [
            cloudMedia("movie_1", lastInteraction: stamp(-60), updatedAt: stamp(-60)),
            ["media_id": "movie_broken", "updated_at": stamp(-59)],   // missing every required field
            cloudMedia("movie_2", lastInteraction: stamp(-58), updatedAt: stamp(-58))
        ]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertNil(result.errorDescription)
        XCTAssertEqual(
            Set(result.titlesToImport.map(\.id)), ["movie_1", "movie_2"],
            "the good rows on either side of the malformed one must still arrive"
        )
    }

    @MainActor
    func testMalformedPageFailsClosed() async {
        stub.malformedGETTables.insert("user_media")

        let result = await impact()

        XCTAssertNotNil(result.errorDescription, "a malformed page must not look like a successful end-of-table")
    }

    @MainActor
    func testHTTPFailureFailsClosed() async {
        stub.failingGETStatuses["user_media"] = 500

        let result = await impact()

        XCTAssertNotNil(result.errorDescription, "a failed page must abort the sync instead of returning partial data")
    }

    @MainActor
    func testUndecodableRowPreventsWatermarkAdvance() async throws {
        _ = localMedia(id: "movie_1", state: .active, lastInteraction: Date().addingTimeInterval(-7200))
        _ = localMedia(id: "movie_2", state: .active, lastInteraction: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [
            cloudMedia("movie_1", state: "Completed", lastInteraction: stamp(-120), updatedAt: stamp(-120)),
            ["media_id": "movie_broken", "updated_at": stamp(-119)],
            cloudMedia("movie_2", state: "Completed", lastInteraction: stamp(-60), updatedAt: stamp(-60))
        ]
        setWatermark(-7200)
        let originalWatermark = UserDefaults.standard.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)

        await sync(approving: ["movie_1", "movie_2"])

        XCTAssertEqual(
            UserDefaults.standard.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue),
            originalWatermark,
            "the malformed row must be retried instead of checkpointed past"
        )
        let stored = try fresh(MediaItem.self, where: #Predicate { $0.id == "movie_2" })
        XCTAssertEqual(stored?.state, .completed, "valid rows around the bad one still apply")
    }

    @MainActor
    func testFailedSaveDoesNotAdvanceCheckpoint() async throws {
        _ = localMedia(id: "movie_1", state: .active, lastInteraction: Date().addingTimeInterval(-7200))
        try save()
        stub.tables["user_media"] = [
            cloudMedia("movie_1", state: "Completed", lastInteraction: stamp(-60), updatedAt: stamp(-60))
        ]
        let originalCheckpoint = Date().addingTimeInterval(-3600).timeIntervalSince1970
        let originalWatermark = stamp(-3600)
        UserDefaults.standard.set(originalCheckpoint, forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue)
        UserDefaults.standard.set(originalWatermark, forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue)
        CloudSyncService.failSaveForTesting = true
        defer { CloudSyncService.failSaveForTesting = false }

        let summary = await CloudSyncService(modelContainer: container).performSelectiveSync(
            approvedImportIDs: ["movie_1"],
            approvedUpdateIDs: ["movie_1"],
            approvedUploadIDs: [],
            syncEpisodes: false
        )

        XCTAssertNotNil(summary.errorDescription)
        XCTAssertEqual(
            UserDefaults.standard.double(forKey: UserDefaultsKeys.cloudSyncLastTimestamp.rawValue),
            originalCheckpoint
        )
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: UserDefaultsKeys.cloudSyncWatermark.rawValue),
            originalWatermark,
            "a failed save must not checkpoint past the pulled rows"
        )
        let stored = try fresh(MediaItem.self, where: #Predicate { $0.id == "movie_1" })
        XCTAssertEqual(stored?.state, .active, "unsaved pulled changes must not become the durable checkpoint")
    }

    @MainActor
    func testRemoteMediaApplyCrossesBatchBoundary() async throws {
        let ids = Set((0..<501).map { String(format: "movie_%03d", $0) })
        let added = stamp(-7200)
        for id in ids {
            _ = localMedia(id: id, state: .active, lastInteraction: Date().addingTimeInterval(-7200), dateAdded: Date().addingTimeInterval(-7200))
        }
        try save()
        stub.tables["user_media"] = ids.sorted().map { id in
            cloudMedia(id, state: "Completed", lastInteraction: stamp(-60), updatedAt: stamp(-60), dateAdded: added)
        }
        setWatermark(-7200)

        await sync(approving: ids)

        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.stateValue == "Completed" })
        let completed = try ModelContext(container).fetch(descriptor)
        XCTAssertEqual(completed.count, 501, "every row across the 500-id preload boundary must reconcile")
    }

    /// The pull must order by `(updated_at, primary key)`. Ordering on `updated_at` alone leaves
    /// rows that share a stamp in planner order, so they can straddle a page boundary and arrive
    /// twice or be skipped.
    @MainActor
    func testPullOrdersByTimestampThenPrimaryKey() async throws {
        stub.tables["user_media"] = [cloudMedia("movie_1", lastInteraction: stamp(-60), updatedAt: stamp(-60))]
        setWatermark(-7200)

        _ = await impact()

        let gets = stub.gets(of: "user_media")
        XCTAssertFalse(gets.isEmpty, "the impact must have fetched user_media")
        XCTAssertTrue(
            gets.contains { $0.query.contains("order=updated_at.asc,media_id.asc") },
            "expected a total ordering, got: \(gets.map(\.query))"
        )
    }

    /// A device that holds no poster has nothing to say about the column. Sending `null` erased a
    /// poster another device had set, because an explicit null means "clear it".
    @MainActor
    func testPushOmitsPosterWhenThisDeviceHasNone() async throws {
        localMedia(id: "movie_1", lastInteraction: Date())
        try save()

        _ = await sync(uploading: ["movie_1"])

        let bodies = stub.posts(to: "user_media").flatMap(\.body)
        XCTAssertFalse(bodies.isEmpty, "the upload must have posted a row")
        for body in bodies {
            XCTAssertNil(
                body["custom_poster_url"],
                "no poster locally means no poster key in the payload: \(body.keys.sorted())"
            )
        }
    }

    /// A deliberate reset is an opinion, and travels as an empty string so it is not mistaken
    /// for "no opinion".
    @MainActor
    func testResetPosterTravelsAsAnEmptyString() async throws {
        let item = localMedia(id: "movie_1", lastInteraction: Date())
        item.customPosterURL = ""
        try save()

        _ = await sync(uploading: ["movie_1"])

        let bodies = stub.posts(to: "user_media").flatMap(\.body)
        XCTAssertEqual(
            bodies.first?["custom_poster_url"] as? String, "",
            "a reset has to be distinguishable from silence"
        )
    }

    // MARK: - Identity

    /// This app pushes `"TV Show"`; Android pushes `"TV"`; the old comparison only
    /// accepted the latter, so a Mac pulling its own show created a movie stub.
    func testRemoteMediaTypeSpellingsResolveToTheSameLocalType() {
        XCTAssertEqual(CloudSyncService.mediaType(forRemoteType: "TV", mediaID: "tv_1399"), .tvShow)
        XCTAssertEqual(CloudSyncService.mediaType(forRemoteType: "TV Show", mediaID: "tv_1399"), .tvShow)
        XCTAssertEqual(CloudSyncService.mediaType(forRemoteType: "Series", mediaID: "tv_42"), .tvShow)
        XCTAssertEqual(CloudSyncService.mediaType(forRemoteType: "Movie", mediaID: "movie_550"), .movie)
        // The id prefix wins when the label disagrees.
        XCTAssertEqual(CloudSyncService.mediaType(forRemoteType: "Movie", mediaID: "tv_7"), .tvShow)
    }

    /// UUIDs are case-insensitive values, but the membership dictionary used to be
    /// keyed case-sensitively, so a lowercase row from another client was dropped.
    @MainActor
    func testLowercaseCollectionIDFromAnotherClientStillAppliesMembership() async throws {
        let collectionID = UUID(uuidString: "0F3C0D0A-1111-4A2B-9C3D-1234567890AB")!
        let collection = MediaCollection(
            id: collectionID, name: "Shared", systemImage: "folder", isSmart: false
        )
        container.mainContext.insert(collection)
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        try save()

        stub.tables["user_collections"] = []
        stub.tables["user_collection_items"] = [[
            "user_id": "mt_sync_scenarios",
            "collection_id": collectionID.uuidString.lowercased(),
            "media_id": "movie_1",
            "is_deleted": false,
            "updated_at": stamp(-60)
        ]]
        setWatermark(-7200)

        _ = await sync()

        let refreshed = try fresh(MediaCollection.self, where: #Predicate { $0.id == collectionID })
        XCTAssertEqual(refreshed?.items.map(\.id), ["movie_1"])
    }

    /// Paused/archived states are real changes; before this they never converged.
    @MainActor
    func testPulledPausedCycleConverges() async throws {
        let item = MediaItem(id: "tv_7", title: "Show", overview: "", type: .tvShow)
        container.mainContext.insert(item)
        let cycleID = UUID()
        let started = Date().addingTimeInterval(-7200)
        let cycle = WatchCycle(
            id: cycleID, mediaID: "tv_7", kind: .tvShow,
            startedAt: started, state: .active
        )
        cycle.stateChangedAt = started
        container.mainContext.insert(cycle)
        try save()

        stub.tables["user_watch_cycles"] = [[
            "user_id": "mt_sync_scenarios",
            "cycle_id": cycleID.uuidString,
            "media_id": "tv_7",
            "kind": "tvShow",
            "started_at": stamp(-7200),
            "completed_at": NSNull(),
            "state": "paused",
            "is_rewatch": false,
            "is_complete": false,
            "scope_episode_ids": [],
            "is_backfilled": false,
            "updated_at": stamp(-60)
        ]]
        setWatermark(-7200)

        _ = await sync()

        let refreshed = try fresh(WatchCycle.self, where: #Predicate { $0.id == cycleID })
        XCTAssertEqual(refreshed?.state, .paused)
        XCTAssertNotNil(refreshed?.stateChangedAt)
    }

    /// A pulled episode watch must update the denormalized counters, not just the row.
    @MainActor
    func testPulledEpisodeWatchUpdatesShowCounters() async throws {
        let item = MediaItem(id: "tv_293610", title: "Show", overview: "", type: .tvShow)
        container.mainContext.insert(item)
        let tv = TVShowDetails(tmdbID: 293610)
        tv.item = item
        item.tvShowDetails = tv
        container.mainContext.insert(tv)
        let season = TVSeason(seasonNumber: 1, name: "S1", episodeCount: 3)
        season.tvShowDetails = tv
        tv.seasons.append(season)
        container.mainContext.insert(season)
        let episode = TVEpisode(
            episodeNumber: 3, seasonNumber: 1, name: "E3", overview: "",
            isWatched: false, showID: 293610
        )
        episode.runtime = 45
        episode.season = season
        season.episodes.append(episode)
        container.mainContext.insert(episode)
        try save()

        stub.tables["user_episodes"] = [[
            "user_id": "mt_sync_scenarios",
            "episode_id": "293610_1_3",
            "show_id": "tv_293610",
            "season_number": 1,
            "episode_number": 3,
            "is_watched": true,
            "watched_date": stamp(-60),
            "updated_at": stamp(-60)
        ]]
        setWatermark(-7200)

        _ = await sync()

        let freshShow = try fresh(TVShowDetails.self, where: #Predicate { $0.tmdbID == 293610 })
        XCTAssertEqual(freshShow?.watchedEpisodesCount, 1, "show progress must follow a pulled watch")
        let freshEpisode = try fresh(TVEpisode.self, where: #Predicate { $0.uniqueID == "293610_1_3" })
        XCTAssertEqual(freshEpisode?.isWatched, true)
        let freshItem = try fresh(MediaItem.self, where: #Predicate { $0.id == "tv_293610" })
        XCTAssertEqual(freshItem?.cachedRuntime, 45, "cached runtime must include the episode")
        let freshSeason = try fresh(TVSeason.self, where: #Predicate { $0.seasonNumber == 1 })
        XCTAssertEqual(freshSeason?.watchedEpisodesCount, 1)
    }

    /// A pulled rewatch state must move the ledger, not just the state string.
    @MainActor
    func testPulledRewatchStateOpensACycle() async throws {
        let item = MediaItem(id: "tv_42", title: "Show", overview: "", type: .tvShow)
        item.stateValue = MediaState.active.rawValue
        item.lastInteractionDate = Date().addingTimeInterval(-7200)
        container.mainContext.insert(item)
        try save()

        stub.tables["user_media"] = [cloudMedia(
            "tv_42",
            type: "TV Show",
            state: "Re-watching",
            lastInteraction: stamp(-60),
            updatedAt: stamp(-60),
            dateAdded: stamp(-7200)
        )]
        setWatermark(-7200)

        _ = await sync(approving: ["tv_42"])

        let refreshed = try fresh(MediaItem.self, where: #Predicate { $0.id == "tv_42" })
        XCTAssertEqual(refreshed?.state, .rewatching)
        XCTAssertEqual(refreshed?.rewatchCount, 1, "a remote rewatch moves the local count")
        let cycles = try ModelContext(container).fetch(FetchDescriptor<WatchCycle>())
        XCTAssertTrue(cycles.contains { $0.isRewatch }, "a rewatch cycle must be opened")
    }

    /// A change that touches only artwork metadata must still propagate; the old diff
    /// gate only looked at state, taste and soft-delete.
    @MainActor
    func testPosterAndPaletteOnlyChangePropagates() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        try save()

        var row = cloudMedia("movie_1", lastInteraction: stamp(-60), updatedAt: stamp(-60))
        row["custom_poster_url"] = "https://img.example/custom.jpg"
        row["theme_color_hex"] = "#222222"
        row["theme_secondary_color_hex"] = "#333333"
        row["theme_muted_color_hex"] = "#444444"
        stub.tables["user_media"] = [row]
        setWatermark(-7200)

        _ = await sync(approving: ["movie_1"])

        let refreshed = try fresh(MediaItem.self, where: #Predicate { $0.id == "movie_1" })
        XCTAssertEqual(refreshed?.customPosterURL, "https://img.example/custom.jpg")
        XCTAssertEqual(refreshed?.themeColorHex, "#222222")
    }

    /// The impact sheet must list a poster-only cloud change, not just state/taste
    /// changes; otherwise the user can never approve it and selective sync skips it.
    @MainActor
    func testPosterOnlyCloudChangeIsListedAsIncomingUpdate() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        try save()

        var row = cloudMedia("movie_1", lastInteraction: stamp(-60), updatedAt: stamp(-60))
        row["custom_poster_url"] = "https://img.example/custom.jpg"
        stub.tables["user_media"] = [row]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpdate.map(\.id), ["movie_1"])
        XCTAssertTrue(result.titlesToUpload.isEmpty)
    }

    @MainActor
    func testPaletteOnlyCloudChangeIsListedAsIncomingUpdate() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        try save()

        var row = cloudMedia("movie_1", lastInteraction: stamp(-60), updatedAt: stamp(-60))
        row["theme_color_hex"] = "#222222"
        row["theme_secondary_color_hex"] = "#333333"
        row["theme_muted_color_hex"] = "#444444"
        stub.tables["user_media"] = [row]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpdate.map(\.id), ["movie_1"])
        XCTAssertTrue(result.titlesToUpload.isEmpty)
    }

    @MainActor
    func testDateAddedOnlyCloudChangeIsListedAsIncomingUpdate() async throws {
        localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200),
                   dateAdded: Date().addingTimeInterval(-3600))
        try save()

        stub.tables["user_media"] = [cloudMedia(
            "movie_1",
            lastInteraction: stamp(-60),
            updatedAt: stamp(-60),
            dateAdded: stamp(-7200)
        )]
        setWatermark(-7200)

        let result = await impact()

        XCTAssertEqual(result.titlesToUpdate.map(\.id), ["movie_1"])
        XCTAssertTrue(result.titlesToUpload.isEmpty)
    }

    /// A pulled state transition must refresh the cached smart badge.
    @MainActor
    func testRemoteDroppedStateClearsStaleSmartBadge() async throws {
        let item = localMedia(id: "movie_1", lastInteraction: Date().addingTimeInterval(-7200))
        item.releaseDate = Date()
        item.syncCachedProperties(dirty: .badge)
        XCTAssertEqual(item.storedSmartBadgeLabel, "PREMIERE")
        try save()

        stub.tables["user_media"] = [cloudMedia(
            "movie_1",
            state: "Dropped",
            lastInteraction: stamp(-60),
            updatedAt: stamp(-60)
        )]
        setWatermark(-7200)

        _ = await sync(approving: ["movie_1"])

        let refreshed = try fresh(MediaItem.self, where: #Predicate { $0.id == "movie_1" })
        XCTAssertEqual(refreshed?.state, .dropped)
        XCTAssertNil(refreshed?.storedSmartBadgeLabel, "a pulled state change must recompute the smart badge")
    }

    /// History for a title this device does not have must not be created by a pull.
    /// The purge fix keeps local rows until their voids are pushed; this is the
    /// other half — the cloud must not resurrect them in the meantime.
    @MainActor
    func testHistoryForAnAbsentTitleIsNotCreated() async throws {
        let cycleID = UUID()
        stub.tables["user_watch_cycles"] = [[
            "user_id": "mt_sync_scenarios",
            "cycle_id": cycleID.uuidString,
            "media_id": "movie_missing",
            "kind": "movie",
            "started_at": stamp(-120),
            "completed_at": NSNull(),
            "state": "active",
            "is_rewatch": false,
            "is_complete": false,
            "scope_episode_ids": [],
            "is_backfilled": false,
            "updated_at": stamp(-120)
        ]]
        stub.tables["user_watch_events"] = [[
            "user_id": "mt_sync_scenarios",
            "event_id": UUID().uuidString,
            "cycle_id": cycleID.uuidString,
            "media_id": "movie_missing",
            "episode_id": NSNull(),
            "watched_at": stamp(-120),
            "source": "manual",
            "timezone_identifier": "UTC",
            "runtime_minutes": NSNull(),
            "voided_at": NSNull(),
            "deduplication_key": "k",
            "is_backfilled": false,
            "updated_at": stamp(-120)
        ]]
        setWatermark(-7200)

        _ = await sync()

        let context = ModelContext(container)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchEvent>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WatchCycle>()).isEmpty)
    }
}
