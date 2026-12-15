import XCTest
import SwiftData
@testable import MediaTracker

private final class ImportCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (@Sendable () -> Void)?

    func attach<Success: Sendable>(_ task: Task<Success, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        cancelAction = { task.cancel() }
    }

    func cancel(at processedCount: Int) {
        guard processedCount == 25 else { return }
        lock.lock()
        let cancelAction = self.cancelAction
        lock.unlock()
        cancelAction?()
    }
}

@MainActor
final class LibraryBackupStreamingTests: MTTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self,
            SeasonCastMember.self, TVEpisode.self, CastMember.self,
            MediaCollection.self, WatchCycle.self, WatchEvent.self
        ])
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    /// Exercises reordered top-level keys, unknown nested fields,
    /// legacy type spellings, escaped strings, both date encodings and season data.
    func testStreamingSourceMatchesWholeBackupDecoder() throws {
        let json = #"""
        {
          "collections": [{
            "id": "2F559A19-9F59-4D6A-A5C4-7A0F3CC9B111",
            "name": "Synthetic Collection",
            "systemImage": "folder",
            "notes": "No production data",
            "isPinned": true,
            "completedItemIDs": ["tv_42"],
            "itemIDs": ["tv_42"]
          }],
          "futureMetadata": {
            "nested": [true, false, null, -1.25e2, {"escaped": "quote: \" slash: \\"}]
          },
          "items": [
            {
              "id": "42",
              "title": "Synthetic \"Show\" ☃",
              "type": "series",
              "state": "Completed",
              "dateAdded": "2024-01-02T03:04:05Z",
              "taste": "Love",
              "watchedEpisodeIDs": ["42_1_1", "42_1_2"],
              "lastInteractionDate": 500000000,
              "lastStateChangeDate": "2024-01-03",
              "watchedEpisodeDates": {"42_1_1": 1700000100},
              "seasonTasteOverrides": {"1": "Love", "2": "Dislike"},
              "posterURL": null,
              "overview": "Café ☃",
              "cachedRuntime": 45
            },
            {
              "id": "movie_43",
              "title": "Second synthetic item",
              "type": "movie",
              "state": "Wishlist",
              "dateAdded": 1700000200,
              "watchedEpisodeIDs": [],
              "overview": "Unknown fields before and after this item remain compatible."
            }
          ],
          "version": 1
        }
        """#
        let data = Data(json.utf8)
        let wholeBackup = try LibraryBackup.createDecoder().decode(LibraryBackup.self, from: data)
        let source = try LibraryBackupSource(data: data)
        let existingKey = MediaItemData.importKey(id: "tv_42", typeRawValue: "TV Show")

        let inspection = try source.inspect(existingKeys: [existingKey])

        XCTAssertEqual(source.version, 1)
        XCTAssertEqual(source.itemCount, 2)
        XCTAssertEqual(source.collectionCount, 1)
        XCTAssertEqual(inspection.existingMatchCount, 1)
        XCTAssertEqual(inspection.newItemsCount, 1)
        XCTAssertEqual(inspection.summary.sampleItems.map(\.id), ["42", "movie_43"])
        XCTAssertEqual(inspection.summary.sampleItems.first?.title, "Synthetic \"Show\" ☃")
        XCTAssertEqual(inspection.summary.sampleItems.first?.state, "Completed")

        var streamedItems: [MediaItemData] = []
        try source.forEachItem { streamedItems.append($0) }
        XCTAssertEqual(streamedItems.map(\.id), wholeBackup.items.map(\.id))
        XCTAssertEqual(streamedItems.map(\.title), wholeBackup.items.map(\.title))
        XCTAssertEqual(streamedItems.map(\.type), wholeBackup.items.map(\.type))
        XCTAssertEqual(streamedItems.map(\.state), wholeBackup.items.map(\.state))
        XCTAssertEqual(streamedItems.map(\.dateAdded), wholeBackup.items.map(\.dateAdded))
        XCTAssertEqual(streamedItems.map(\.taste), wholeBackup.items.map(\.taste))
        XCTAssertEqual(streamedItems.map(\.overview), wholeBackup.items.map(\.overview))
        XCTAssertEqual(streamedItems.first?.watchedEpisodeIDs, wholeBackup.items.first?.watchedEpisodeIDs)
        XCTAssertEqual(streamedItems.first?.watchedEpisodeDates, wholeBackup.items.first?.watchedEpisodeDates)
        XCTAssertEqual(streamedItems.first?.seasonTasteOverrides, [1: "Love", 2: "Dislike"])
        XCTAssertEqual(streamedItems.first?.lastInteractionDate, Date(timeIntervalSinceReferenceDate: 500_000_000))
        XCTAssertEqual(streamedItems.first?.lastStateChangeDate, wholeBackup.items.first?.lastStateChangeDate)

        var streamedCollections: [CollectionBackupData] = []
        try source.forEachCollection { streamedCollections.append($0) }
        XCTAssertEqual(streamedCollections.map(\.id), wholeBackup.collections?.map(\.id))
        XCTAssertEqual(streamedCollections.first?.itemIDs, ["tv_42"])
        XCTAssertEqual(streamedCollections.first?.notes, "No production data")
    }

    func testInspectionValidatesItemsBeyondThePreviewSample() throws {
        var items: [[String: Any]] = (1...6).map { number in
            [
                "id": "\(number)",
                "title": "Synthetic \(number)",
                "type": "Movie",
                "state": "Wishlist",
                "dateAdded": 1_700_000_000
            ]
        }
        items[5].removeValue(forKey: "title")
        let data = try JSONSerialization.data(withJSONObject: ["items": items, "version": 1])
        let source = try LibraryBackupSource(data: data)

        XCTAssertThrowsError(try source.inspect(existingKeys: [])) { error in
            XCTAssertTrue(error is DecodingError)
        }
    }

    func testEmptyItemsAndNullOrMissingCollectionsAreCompatible() throws {
        for json in [
            "{\"items\": [], \"version\": 1}",
            "{\"items\": [], \"collections\": null, \"version\": 1}"
        ] {
            let source = try LibraryBackupSource(data: Data(json.utf8))
            let inspection = try source.inspect(existingKeys: [])
            XCTAssertEqual(inspection.summary.itemCount, 0)
            XCTAssertEqual(inspection.summary.collectionCount, 0)
            XCTAssertTrue(inspection.summary.sampleItems.isEmpty)
            var delivered = 0
            XCTAssertNoThrow(try source.forEachItem { _ in delivered += 1 })
            XCTAssertEqual(delivered, 0, "Empty backup must not invoke the item body")
        }
    }

    func testInspectionRejectsInvalidItemSchemas() throws {
        for item in ["null", "{}", "{\"id\": \"1\", \"title\": 42, \"type\": \"Movie\", \"state\": \"Wishlist\", \"dateAdded\": 1}"] {
            let data = Data("{\"items\": [\(item)], \"version\": 1}".utf8)
            let source = try LibraryBackupSource(data: data)
            XCTAssertThrowsError(try source.inspect(existingKeys: []))
        }
    }

    func testInspectionRejectsInvalidCollectionSchemas() throws {
        for collection in [
            "null",
            "{}",
            "{\"id\": \"2F559A19-9F59-4D6A-A5C4-7A0F3CC9B111\", \"name\": 42}"
        ] {
            let data = Data("{\"items\": [], \"collections\": [\(collection)], \"version\": 1}".utf8)
            let source = try LibraryBackupSource(data: data)
            XCTAssertThrowsError(try source.inspect(existingKeys: []))
        }
    }

    func testMalformedBackupsAreRejectedWithoutPartialDecode() {
        let invalidJSON = [
            "",
            "[]",
            "{}",
            "{\"items\": []}",
            "{\"items\": {}}",
            "{\"items\": [}",
            "{\"items\": [],}",
            "{\"items\": []} trailing",
            "{\"items\": [], \"unknown\": \"bad\\q\"}",
            "{\"items\": [], \"unknown\": 01}",
            "{\"items\": [], \"collections\": {}}",
            "{\"items\": [], \"version\": \"1\"}"
        ]

        for json in invalidJSON {
            XCTAssertThrowsError(try LibraryBackupSource(data: Data(json.utf8)), "JSON: \(json)")
        }
    }

    func testCancellationStopsStreamingBeforeAnItemIsDelivered() async throws {
        let data = try makeSyntheticBackupData(itemCount: 3)
        let source = try LibraryBackupSource(data: data)
        let task = Task { () throws -> Int in
            var delivered = 0
            try source.forEachItem { _ in
                try Task.checkCancellation()
                delivered += 1
            }
            return delivered
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("A cancelled backup stream must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testStreamingImportCancellationPreservesCheckpointAndPartialCounts() async throws {
        let data = try makeSyntheticBackupData(itemCount: 26)
        let source = try LibraryBackupSource(data: data)
        let container = try makeContainer()
        let service = BackgroundDataService(modelContainer: container)
        let cancellation = ImportCancellationBox()
        let (progressStream, progressContinuation) = AsyncStream<ImportProgress>.makeStream()
        defer { progressContinuation.finish() }
        let (startStream, startContinuation) = AsyncStream<Void>.makeStream()

        let task = Task { () throws -> (imported: Int, merged: Int, skipped: Int, itemsNeedingBackfill: [String]) in
            for await _ in startStream { break }
            return try await service.importLibraryData(
                source: source,
                strategy: .skip,
                triggerPostImportBackfill: false
            ) { progress in
                cancellation.cancel(at: progress.processedCount)
                progressContinuation.yield(progress)
            }
        }
        cancellation.attach(task)
        startContinuation.yield(())
        startContinuation.finish()

        let result = try await task.value
        XCTAssertEqual(result.imported, 25)
        XCTAssertEqual(result.merged, 0)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<MediaItem>()).count, 25)

        var progress: [ImportProgress] = []
        for await value in progressStream.prefix(2) {
            progress.append(value)
        }
        XCTAssertEqual(progress.count, 2)
        XCTAssertEqual(progress.first?.processedCount, 25)
        XCTAssertTrue(progress.first?.isCancelled == false)
        XCTAssertEqual(progress.last?.processedCount, 25)
        XCTAssertEqual(progress.last?.currentTitle, "Synthetic Item 26")
        XCTAssertTrue(progress.last?.isCancelled == true)
        XCTAssertTrue(progress.last?.isFinished == false)
    }

    func testStreamingImportPreservesProgressItemsCollectionsAndWatchHistory() async throws {
        let itemCount = 26
        let collectionID = UUID(uuidString: "6E2245D2-B6E4-4A7B-9B70-32A3D67F2222")!
        let data = try makeSyntheticBackupData(itemCount: itemCount, collectionID: collectionID)
        let source = try LibraryBackupSource(data: data)
        _ = try source.inspect(existingKeys: [])
        let container = try makeContainer()
        let context = container.mainContext
        let service = BackgroundDataService(modelContainer: container)
        let (progressStream, progressContinuation) = AsyncStream<ImportProgress>.makeStream()
        defer { progressContinuation.finish() }

        let result = try await service.importLibraryData(
            source: source,
            strategy: .skip,
            triggerPostImportBackfill: false
        ) { progress in
            progressContinuation.yield(progress)
        }

        XCTAssertEqual(result.imported, itemCount)
        XCTAssertEqual(result.merged, 0)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.itemsNeedingBackfill.count, itemCount)
        try await service.importCollections(source: source)

        let importedItems = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(importedItems.count, itemCount)
        let completed = try XCTUnwrap(importedItems.first { $0.id == "movie_1" })
        XCTAssertEqual(completed.title, "Synthetic Item 1")
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.tasteValue, "Like")
        XCTAssertEqual(completed.cachedRuntime, 90)
        XCTAssertEqual(completed.overview, "Synthetic overview 1")
        XCTAssertEqual(completed.dateAdded, Date(timeIntervalSince1970: 1_700_000_001))

        let collections = try context.fetch(FetchDescriptor<MediaCollection>())
        XCTAssertEqual(collections.count, 1)
        XCTAssertEqual(collections.first?.id, collectionID)
        XCTAssertEqual(collections.first?.items.count, itemCount)
        XCTAssertEqual(collections.first?.completedItemIDs, ["movie_1"])

        let events = try context.fetch(FetchDescriptor<WatchEvent>())
        XCTAssertEqual(events.count, 1, "Streaming import must retain movie watch-history semantics")
        XCTAssertEqual(events.first?.mediaID, "movie_1")
        XCTAssertEqual(events.first?.watchedAt, Date(timeIntervalSince1970: 1_700_000_001))

        // Twenty-six items produce checkpoints at 25, 26, and final completion.
        var progress: [ImportProgress] = []
        for await value in progressStream.prefix(3) {
            progress.append(value)
        }
        XCTAssertEqual(progress.count, 3)
        XCTAssertEqual(progress.first?.processedCount, 25)
        XCTAssertTrue(progress.first?.isFinished == false)
        XCTAssertTrue(progress.dropFirst().allSatisfy { $0.processedCount == itemCount && $0.totalCount == itemCount })
        XCTAssertEqual(progress.last?.processedCount, itemCount)
        XCTAssertEqual(progress.last?.importedCount, itemCount)
        XCTAssertTrue(progress.last?.isFinished == true)
        XCTAssertTrue(progress.last?.isCancelled == false)
    }

    // MARK: - Watch ledger and format version

    func testBackupRoundTripRestoresWatchLedger() async throws {
        let sourceContainer = try makeContainer()
        let sourceContext = sourceContainer.mainContext
        let watchedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let item = MediaItem(
            id: "movie_1", title: "Ledger Film", overview: "",
            posterURL: nil, releaseDate: nil, type: .movie
        )
        sourceContext.insert(item)
        let cycle = WatchCycle(
            mediaID: "movie_1", kind: .movie,
            startedAt: watchedAt, completedAt: watchedAt,
            state: .completed, isRewatch: true, isComplete: true
        )
        sourceContext.insert(cycle)
        let event = WatchEvent(
            cycleID: cycle.id, mediaID: "movie_1", watchedAt: watchedAt,
            source: .manual, deduplicationKey: "\(cycle.id):movie_1:watch"
        )
        sourceContext.insert(event)
        try sourceContext.save()

        let backup = LibraryBackupBuilder.build(items: [item], context: sourceContext)
        XCTAssertEqual(backup.version, LibraryBackup.currentVersion)
        XCTAssertEqual(backup.watchCycles?.count, 1)
        XCTAssertEqual(backup.watchEvents?.count, 1)

        let data = try LibraryBackupBuilder.encode(backup, prettyPrinted: true)
        let decoded = try LibraryBackup.createDecoder().decode(LibraryBackup.self, from: data)
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.watchCycles?.first?.id, cycle.id)
        XCTAssertEqual(decoded.watchEvents?.first?.id, event.id)

        let targetContainer = try makeContainer()
        let service = BackgroundDataService(modelContainer: targetContainer)
        let source = try LibraryBackupSource(data: data)
        _ = try await service.importLibraryData(
            source: source, strategy: .skip, triggerPostImportBackfill: false
        )

        let targetContext = targetContainer.mainContext
        let cycles = try targetContext.fetch(FetchDescriptor<WatchCycle>())
        let events = try targetContext.fetch(FetchDescriptor<WatchEvent>())
        XCTAssertEqual(cycles.map(\.id), [cycle.id])
        XCTAssertEqual(events.map(\.id), [event.id])
        XCTAssertEqual(cycles.first?.isRewatch, true)
        XCTAssertEqual(cycles.first?.isComplete, true)
        XCTAssertEqual(events.first?.watchedAt, watchedAt)
        XCTAssertEqual(events.first?.mediaID, "movie_1")
    }

    func testBackupSourceRejectsNewerFormatVersion() {
        let data = Data("{\"items\": [], \"version\": 99}".utf8)
        XCTAssertThrowsError(try LibraryBackupSource(data: data)) { error in
            XCTAssertTrue(error is LibraryBackupCompatibilityError)
        }
    }

    func testLegacyReferenceDateAfter2032IsNotMisreadAsEpoch() throws {
        // 1_010_000_000 seconds after the 2001 reference date is 2033-01-25.
        // The old `> 1e9` heuristic decoded it as 1970 + 1.01e9 = 2002.
        let data = Data(#"{"items":[{"id":"movie_1","title":"t","type":"Movie","state":"Wishlist","dateAdded":1010000000}],"version":1}"#.utf8)
        let backup = try LibraryBackup.createDecoder().decode(LibraryBackup.self, from: data)
        XCTAssertEqual(Calendar.current.component(.year, from: backup.items[0].dateAdded), 2033)
    }

    func testEpochNumericDatesStillDecode() throws {
        let data = Data(#"{"items":[{"id":"movie_1","title":"t","type":"Movie","state":"Wishlist","dateAdded":1700000000}],"version":1}"#.utf8)
        let backup = try LibraryBackup.createDecoder().decode(LibraryBackup.self, from: data)
        XCTAssertEqual(Calendar.current.component(.year, from: backup.items[0].dateAdded), 2023)
    }

    /// Under .overwrite a backup is authoritative for ledger rows too: a previously
    /// voided event must not stay active and a cleared cycle scope must not stick.
    func testOverwriteImportRestoresVoidedEventsAndClearedCycleScope() async throws {
        let mediaID = "movie_1"
        let cycleID = UUID()
        let eventID = UUID()
        let watchedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let voidedAt = watchedAt.addingTimeInterval(60)

        let sourceContainer = try makeContainer()
        let sourceContext = sourceContainer.mainContext
        let sourceItem = MediaItem(id: mediaID, title: "Ledger Film", overview: "", type: .movie)
        sourceContext.insert(sourceItem)
        sourceContext.insert(WatchCycle(
            id: cycleID, mediaID: mediaID, kind: .movie,
            startedAt: watchedAt, completedAt: watchedAt, state: .completed,
            isRewatch: true, isComplete: true, scopeEpisodeIDs: []
        ))
        sourceContext.insert(WatchEvent(
            id: eventID, cycleID: cycleID, mediaID: mediaID, watchedAt: watchedAt,
            source: .manual, voidedAt: voidedAt, deduplicationKey: "k"
        ))
        try sourceContext.save()
        let backup = LibraryBackupBuilder.build(items: [sourceItem], context: sourceContext)

        let targetContainer = try makeContainer()
        let targetContext = targetContainer.mainContext
        targetContext.insert(MediaItem(id: mediaID, title: "Existing", overview: "", type: .movie))
        targetContext.insert(WatchCycle(
            id: cycleID, mediaID: mediaID, kind: .movie,
            startedAt: watchedAt, completedAt: watchedAt, state: .completed,
            scopeEpisodeIDs: ["stale-scope"]
        ))
        targetContext.insert(WatchEvent(
            id: eventID, cycleID: cycleID, mediaID: mediaID, watchedAt: watchedAt,
            source: .manual, deduplicationKey: "k"
        ))
        try targetContext.save()

        let service = BackgroundDataService(modelContainer: targetContainer)
        _ = await service.importLibraryData(
            backup: backup, strategy: .overwrite, triggerPostImportBackfill: false
        )

        let verifyContext = ModelContext(targetContainer)
        let cycles = try verifyContext.fetch(FetchDescriptor<WatchCycle>())
        XCTAssertEqual(cycles.first?.scopeEpisodeIDs, [], "an overwrite must be able to clear the scope")
        let events = try verifyContext.fetch(FetchDescriptor<WatchEvent>())
        XCTAssertEqual(events.first?.voidedAt, voidedAt, "a backup's voided event must replace an active local copy")
    }

    private func makeSyntheticBackupData(
        itemCount: Int,
        collectionID: UUID = UUID(uuidString: "6E2245D2-B6E4-4A7B-9B70-32A3D67F2222")!
    ) throws -> Data {
        var items = [[String: Any]]()
        items.reserveCapacity(itemCount)
        for number in 1...itemCount {
            var item: [String: Any] = [:]
            item["id"] = "\(number)"
            item["title"] = "Synthetic Item \(number)"
            item["type"] = "Movie"
            item["state"] = number == 1 ? "Completed" : "Wishlist"
            item["dateAdded"] = 1_700_000_000 + number
            if number == 1 {
                item["lastStateChangeDate"] = 1_700_000_000 + number
            } else {
                item["lastStateChangeDate"] = NSNull()
            }
            item["taste"] = "Like"
            item["overview"] = "Synthetic overview \(number)"
            item["cachedRuntime"] = 90
            items.append(item)
        }
        let itemIDs = (1...itemCount).map { "movie_\($0)" }
        var collection: [String: Any] = [:]
        collection["id"] = collectionID.uuidString
        collection["name"] = "Synthetic Collection"
        collection["systemImage"] = "folder"
        collection["isPinned"] = false
        collection["completedItemIDs"] = ["movie_1"]
        collection["itemIDs"] = itemIDs
        let backup: [String: Any] = [
            "futureField": ["array", true, 42],
            "items": items,
            "collections": [collection],
            "version": 1
        ]
        return try JSONSerialization.data(
            withJSONObject: backup,
            options: [.prettyPrinted, .sortedKeys]
        )
    }
}
