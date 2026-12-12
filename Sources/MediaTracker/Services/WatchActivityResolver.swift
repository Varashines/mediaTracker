import Foundation
import SwiftData

struct WatchActivityCandidate: Sendable {
    let id: PersistentIdentifier
    let mediaID: String
    let title: String
    let type: MediaType
    let watchedAt: Date
}

enum WatchActivityResolver {
    static func latestWatchDate(for item: MediaItem, context: ModelContext) -> Date? {
        latestWatchDates(for: [item], context: context)[item.id]
    }

    static func latestWatchDates(for items: [MediaItem], context: ModelContext) -> [String: Date] {
        let mediaIDs = Set(items.map(\.id))
        let showIDs = Set(items.compactMap { item -> Int? in
            guard item.type == .tvShow else { return nil }
            return Int(item.id.split(separator: "_").last ?? "")
        })
        let completedMovieDates = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, Date)? in
            guard item.type == .movie, item.state == .completed, let date = item.lastStateChangeDate else { return nil }
            return (item.id, date)
        })
        return latestWatchDates(
            mediaIDs: mediaIDs,
            showIDs: showIDs,
            completedMovieDates: completedMovieDates,
            context: context
        )
    }

    static func latestWatchDates(
        mediaIDs: Set<String>,
        showIDs: Set<Int>,
        completedMovieDates: [String: Date],
        context: ModelContext
    ) -> [String: Date] {
        guard !mediaIDs.isEmpty else { return [:] }
        var dates: [String: Date] = [:]
        let mediaIDArray = Array(mediaIDs)
        let chunkSize = LibraryScanLimits.refinementBatchSize

        for start in stride(from: 0, to: mediaIDArray.count, by: chunkSize) {
            let chunk = Array(mediaIDArray[start..<min(start + chunkSize, mediaIDArray.count)])
            var eventDescriptor = FetchDescriptor<WatchEvent>(
                predicate: #Predicate<WatchEvent> { event in
                    chunk.contains(event.mediaID) && event.voidedAt == nil
                }
            )
            eventDescriptor.propertiesToFetch = [\.mediaID, \.episodeID, \.watchedAt, \.voidedAt]
            if let events = try? context.fetch(eventDescriptor) {
                for event in events {
                    guard event.isActive else { continue }
                    dates[event.mediaID] = max(dates[event.mediaID] ?? .distantPast, event.watchedAt)
                }
            }
        }

        if !showIDs.isEmpty {
            // `showID` is not indexed, so avoid a huge optional-IN predicate.
            // Page through the unique-ID index and release each batch before
            // fetching the next one instead of retaining every watched episode.
            var episodeDescriptor = FetchDescriptor<TVEpisode>(
                predicate: #Predicate<TVEpisode> { $0.isWatched == true }
            )
            episodeDescriptor.propertiesToFetch = [\.uniqueID, \.showID, \.isWatched, \.watchedDate, \.lastWatchedDate]
            episodeDescriptor.sortBy = [SortDescriptor<TVEpisode>(\.uniqueID, order: .forward)]
            var offset = 0
            while true {
                var batchDescriptor = episodeDescriptor
                batchDescriptor.fetchLimit = chunkSize
                batchDescriptor.fetchOffset = offset
                guard let episodes = try? context.fetch(batchDescriptor), !episodes.isEmpty else { break }
                for episode in episodes {
                    guard let showID = episode.showID, showIDs.contains(showID),
                          let date = episode.watchedDate ?? episode.lastWatchedDate else { continue }
                    let mediaID = "tv_\(showID)"
                    dates[mediaID] = max(dates[mediaID] ?? .distantPast, date)
                }
                if episodes.count < chunkSize { break }
                offset += episodes.count
            }
        }

        for (mediaID, date) in completedMovieDates where dates[mediaID] == nil {
            dates[mediaID] = date
        }
        return dates
    }

    static func candidates(type: MediaType, context: ModelContext) -> [WatchActivityCandidate] {
        candidates(types: [type], context: context)
    }

    static func candidates(types: [MediaType], context: ModelContext) -> [WatchActivityCandidate] {
        let rawTypes = Set(types.map(\.rawValue))
        let wishlist = MediaState.wishlistRaw
        let predicate = #Predicate<MediaItem> { item in
            item.isSoftDeleted == false && rawTypes.contains(item.typeValue) && item.stateValue != wishlist
        }
        let batchSize = LibraryScanLimits.refinementBatchSize
        var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
        descriptor.propertiesToFetch = MediaItem.thumbnailProperties
        descriptor.sortBy = [SortDescriptor<MediaItem>(\.id, order: .forward)]

        // Retain only the values needed by this result, not full SwiftData models
        // and their relationship graphs.
        var rows: [(id: PersistentIdentifier, mediaID: String, title: String, type: MediaType, state: String, stateChanged: Date?)] = []
        var offset = 0
        while true {
            if Task.isCancelled { break }
            var batchDescriptor = descriptor
            batchDescriptor.fetchLimit = batchSize
            batchDescriptor.fetchOffset = offset
            guard let batch = try? context.fetch(batchDescriptor), !batch.isEmpty else { break }
            rows.append(contentsOf: batch.map { item in
                (item.persistentModelID, item.id, item.title, item.type ?? .movie, item.stateValue, item.lastStateChangeDate)
            })
            if batch.count < batchSize { break }
            offset += batch.count
        }

        let dates = latestWatchDates(
            mediaIDs: Set(rows.map(\.mediaID)),
            showIDs: Set(rows.compactMap { $0.type == .tvShow ? Int($0.mediaID.split(separator: "_").last ?? "") : nil }),
            completedMovieDates: Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, Date)? in
                guard row.type == .movie, row.state == MediaState.completedRaw, let date = row.stateChanged else { return nil }
                return (row.mediaID, date)
            }),
            context: context
        )
        return rows.compactMap { row -> WatchActivityCandidate? in
            guard let date = dates[row.mediaID] else { return nil }
            return WatchActivityCandidate(
                id: row.id,
                mediaID: row.mediaID,
                title: row.title,
                type: row.type,
                watchedAt: date
            )
        }
        .sorted {
            if $0.watchedAt != $1.watchedAt { return $0.watchedAt > $1.watchedAt }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    static func recentItemIDs(
        type: MediaType,
        cutoff: Date,
        limit: Int,
        context: ModelContext
    ) -> [PersistentIdentifier] {
        recentItemIDs(
            candidates: candidates(type: type, context: context),
            cutoff: cutoff,
            limit: limit
        )
    }

    static func recentCandidates(
        candidates: [WatchActivityCandidate],
        cutoff: Date,
        limit: Int
    ) -> [WatchActivityCandidate] {
        Array(candidates.lazy.filter { $0.watchedAt >= cutoff }.prefix(limit))
    }

    static func recentItemIDs(
        candidates: [WatchActivityCandidate],
        cutoff: Date,
        limit: Int
    ) -> [PersistentIdentifier] {
        recentCandidates(candidates: candidates, cutoff: cutoff, limit: limit).map(\.id)
    }
}
