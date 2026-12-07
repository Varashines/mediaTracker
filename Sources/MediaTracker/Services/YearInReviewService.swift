import Foundation
import os
import SwiftData

/// In-memory snapshot cache for the year review (mirrors `ScopedStatsCache`).
/// Revisits are instant; invalidated on any media state change. Holds a strong
/// reference to the container so its `ObjectIdentifier` can't be reused by a
/// deallocated container (which would return a stale review for another store).
@MainActor
final class YearReviewCache {
    static let shared = YearReviewCache()
    private init() {}

    private struct CacheKey: Hashable {
        let containerID: ObjectIdentifier
        let year: Int
    }

    private var cache: [CacheKey: (container: ModelContainer, review: YearInReview)] = [:]

    func review(containerID: ObjectIdentifier, year: Int) -> YearInReview? {
        cache[CacheKey(containerID: containerID, year: year)]?.review
    }

    func setReview(_ review: YearInReview, containerID: ObjectIdentifier, year: Int, container: ModelContainer) {
        let key = CacheKey(containerID: containerID, year: year)
        cache[key] = (container, review)
    }

    func invalidate() {
        cache.removeAll()
    }
}

/// Per-day watch activity for a single day of the review year.
struct YearDayActivity: Sendable, Equatable {
    var minutes: Int
    var episodes: Int
    var movies: Int

    static let zero = YearDayActivity(minutes: 0, episodes: 0, movies: 0)
}

/// A single title watched on a given day (movie completion or TV show with
/// watched episodes that day).
struct YearWatchedTitle: Sendable, Identifiable, Hashable, Equatable {
    let id: PersistentIdentifier
    /// Stable media id (`tv_123`, `movie_456`) for persistence and title matching.
    let mediaID: String
    let title: String
    let posterURL: String?
    let type: MediaType
    let tasteValue: String
    /// Episodes watched that day (0 for movies).
    let episodeCount: Int
}

struct YearRewatchedTitle: Sendable, Identifiable, Hashable, Equatable {
    let id: PersistentIdentifier
    let mediaID: String
    let title: String
    let posterURL: String?
    let type: MediaType
    let rewatchCount: Int
}

/// Per-title viewing rhythm for the year: how many episodes, how often it
/// was binged in one day, and how many episodes were watched within a day of
/// airing. Movies are absent from this map.
struct YearTitleWatchPattern: Sendable, Equatable {
    let episodeCount: Int
    let distinctDays: Int
    let distinctWeeks: Int
    let maxEpisodesInDay: Int
    let immediateCount: Int
    let withinWeekCount: Int
    let lastWatched: Date
    /// Completion of the latest watched season against episodes that have
    /// already aired, not the season's full episode order.
    let completion: Double
    let airedEpisodeCount: Int
    let watchedAiredEpisodeCount: Int
}

/// Snapshot of a single year's review: watch-activity heatmap data, the set of
/// titles released that year and watched by the user, and taste derived ONLY
/// from that released-that-year set (not general library taste).
struct YearInReview: Sendable {
    let year: Int
    let activityByDay: [Date: YearDayActivity]
    /// Titles watched per calendar day (for day drill-down + month collages).
    let titlesByDay: [Date: [YearWatchedTitle]]
    let totalMinutes: Int
    let totalSeriesMinutes: Int
    let totalMovieMinutes: Int
    let totalEpisodes: Int
    let totalMovies: Int
    let totalSeries: Int
    let totalDaysWatched: Int
    let busiestDay: (day: Date, minutes: Int)?
    let totalRewatches: Int
    let titlesRewatched: Int
    let rewatchedTitles: [YearRewatchedTitle]
    let titleWatchPatterns: [String: YearTitleWatchPattern]
    let releasedTitleIDs: Set<PersistentIdentifier>
    /// Release dates used by the film share score (`release -> first watch`).
    let releaseDateByMediaID: [String: Date]

    func monthStats(for month: Date) -> (movies: Int, series: Int, minutes: Int) {
        let calendar = Calendar.current
        var movies = 0
        var series = 0
        var minutes = 0
        var seenSeries = Set<PersistentIdentifier>()
        for (day, act) in activityByDay {
            if calendar.isDate(day, equalTo: month, toGranularity: .month) {
                movies += act.movies
                minutes += act.minutes
            }
        }
        // Count distinct TV titles directly instead of going through the
        // sorted/deduped monthTitles pipeline.
        for day in titlesByDay.keys where calendar.isDate(day, equalTo: month, toGranularity: .month) {
            for title in titlesByDay[day] ?? [] where title.type == .tvShow {
                if seenSeries.insert(title.id).inserted { series += 1 }
            }
        }
        return (movies, series, minutes)
    }

    func monthTitles(for month: Date) -> [YearWatchedTitle] {
        let calendar = Calendar.current
        var seen = Set<PersistentIdentifier>()
        var result: [YearWatchedTitle] = []
        let sortedDays = titlesByDay.keys
            .filter { calendar.isDate($0, equalTo: month, toGranularity: .month) }
            .sorted()

        for day in sortedDays {
            for title in titlesByDay[day] ?? [] {
                if seen.insert(title.id).inserted {
                    result.append(title)
                }
            }
        }

        return result.sorted {
            let r0 = Self.tasteRank($0.tasteValue)
            let r1 = Self.tasteRank($1.tasteValue)
            if r0 != r1 { return r0 < r1 }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    /// A de-duplicated, taste-ranked set of titles watched during this review
    /// year. This powers the recap card without requiring another SwiftData
    /// fetch or coupling its title choices to a particular calendar day.
    func allWatchedTitles() -> [YearWatchedTitle] {
        var titlesByID: [PersistentIdentifier: YearWatchedTitle] = [:]
        // Sorted so the last entry for a show carries the most recently
        // watched season's effective taste.
        for day in titlesByDay.keys.sorted() {
            for title in titlesByDay[day] ?? [] {
                guard let existing = titlesByID[title.id] else {
                    titlesByID[title.id] = title
                    continue
                }

                // A series can appear on multiple watched days. Preserve one title
                // record while combining its yearly episode engagement for recap
                // ranking. Movies appear at most once and retain their zero count.
                titlesByID[title.id] = YearWatchedTitle(
                    id: existing.id,
                    mediaID: existing.mediaID,
                    title: existing.title,
                    posterURL: existing.posterURL,
                    type: existing.type,
                    tasteValue: title.tasteValue,
                    episodeCount: existing.episodeCount + title.episodeCount
                )
            }
        }

        return titlesByID.values.sorted {
            let r0 = Self.tasteRank($0.tasteValue)
            let r1 = Self.tasteRank($1.tasteValue)
            if r0 != r1 { return r0 < r1 }
            if $0.episodeCount != $1.episodeCount { return $0.episodeCount > $1.episodeCount }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    /// Liked and loved titles released during the review year make the most
    /// personal default featured picks. Older titles remain available in the
    /// watch log, but are intentionally excluded from share-card candidates.
    func favoriteCandidates() -> [YearWatchedTitle] {
        let released = allWatchedTitles().filter { releasedTitleIDs.contains($0.id) }
        let favorites = released.filter {
            switch $0.tasteValue {
            case "Love", "Loved", "Like", "Liked":
                return true
            default:
                return false
            }
        }
        return favorites.isEmpty ? released : favorites
    }

    /// Explicitly loved titles released during the review year for the Year in
    /// Review poster wall.
    func lovedCandidates() -> [YearWatchedTitle] {
        allWatchedTitles().filter {
            releasedTitleIDs.contains($0.id) && ($0.tasteValue == "Love" || $0.tasteValue == "Loved")
        }
    }

    private static func tasteRank(_ taste: String) -> Int {
        switch taste {
        case "Love", "Loved": return 0
        case "Like", "Liked": return 1
        case "Dislike", "Disliked": return 3
        default: return 2
        }
    }

    static func empty(year: Int) -> YearInReview {
        YearInReview(
            year: year,
            activityByDay: [:],
            titlesByDay: [:],
            totalMinutes: 0,
            totalSeriesMinutes: 0,
            totalMovieMinutes: 0,
            totalEpisodes: 0,
            totalMovies: 0,
            totalSeries: 0,
            totalDaysWatched: 0,
            busiestDay: nil,
            totalRewatches: 0,
            titlesRewatched: 0,
            rewatchedTitles: [],
            titleWatchPatterns: [:],
            releasedTitleIDs: [],
            releaseDateByMediaID: [:]
        )
    }
}

@ModelActor
actor YearInReviewService {
    nonisolated static func shared(modelContainer: ModelContainer) -> YearInReviewService {
        YearInReviewService(modelContainer: modelContainer)
    }

    func compute(year: Int) async -> YearInReview {
        let signposter = OSSignposter(subsystem: "com.mediaTracker", category: "yearReview")
        let computeState = signposter.beginInterval("compute")
        defer { signposter.endInterval("compute", computeState) }

        // Fast path: return the in-memory snapshot if one exists for this store.
        let containerID = ObjectIdentifier(modelContext.container)
        if let cached = await YearReviewCache.shared.review(containerID: containerID, year: year) {
            return cached
        }

        let calendar = Calendar.current
        // Distinct weeks use ISO-8601 weeks so ranking does not change with the
        // user's locale (first weekday / minimum days in a week).
        var isoWeekCalendar = Calendar(identifier: .iso8601)
        isoWeekCalendar.timeZone = calendar.timeZone
        guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
              let end = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1)) else {
            return .empty(year: year)
        }
        // Completion is measured as of the review cutoff, never against
        // episodes that have not aired yet.
        let cutoff = min(Date(), end)

        let itemBatchSize = LibraryScanLimits.refinementBatchSize
        var itemDescriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.isSoftDeleted == false })
        itemDescriptor.propertiesToFetch = MediaItem.thumbnailProperties
        itemDescriptor.fetchLimit = itemBatchSize
        var itemOffset = 0
        itemDescriptor.fetchOffset = itemOffset
        var allItems: [MediaItem] = []
        while true {
            if Task.isCancelled { break }
            let batch = (try? modelContext.fetch(itemDescriptor)) ?? []
            allItems.append(contentsOf: batch)
            guard batch.count == itemBatchSize else { break }
            itemOffset += itemBatchSize
            itemDescriptor.fetchOffset = itemOffset
        }
        let itemByMediaID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })
        let releaseDateByMediaID = Dictionary(uniqueKeysWithValues: allItems.compactMap { item -> (String, Date)? in
            guard let releaseDate = item.releaseDate else { return nil }
            return (item.id, releaseDate)
        })
        var itemByShowID: [Int: MediaItem] = [:]
        for item in allItems where item.typeValue == "TV Show" {
            let tmdbString = item.id.split(separator: "_").last.map(String.init) ?? ""
            if let showID = Int(tmdbString) { itemByShowID[showID] = item }
        }

        var seasonDescriptor = FetchDescriptor<TVSeason>(
            predicate: #Predicate { $0.seasonNumber > 0 }
        )
        seasonDescriptor.propertiesToFetch = [\.showID, \.seasonNumber, \.tasteOverrideRaw]
        let seasons = (try? modelContext.fetch(seasonDescriptor)) ?? []
        var seasonTaste: [String: String] = [:]
        for season in seasons {
            if let override = season.tasteOverrideRaw, let showID = season.showID {
                seasonTaste["\(showID)_\(season.seasonNumber)"] = override
            }
        }

        var eventDescriptor = FetchDescriptor<WatchEvent>(
            predicate: #Predicate { event in
                event.watchedAt >= start && event.watchedAt < end && event.voidedAt == nil
            }
        )
        eventDescriptor.propertiesToFetch = [\.mediaID, \.episodeID, \.watchedAt, \.runtimeMinutes, \.voidedAt]
        let events = (try? modelContext.fetch(eventDescriptor)) ?? []
        // Any ledger row dedupes a movie completion.
        let eventMediaIDs = Set(events.map(\.mediaID))
        // Only episode-level ledger rows dedupe the episode projection. A movie-shaped row
        // (nil episodeID) on a TV show is legacy corruption from cloud sync; it must not
        // suppress the show's real episode rows as well as being ignored below.
        let episodeEventMediaIDs = Set(events.compactMap { $0.episodeID != nil ? $0.mediaID : nil })

        // 1. TV episodes watched within the year (drives per-day activity + TV "watched" ids).
        //    Season 0 (specials) are excluded, matching the app's progress logic.
        //    Note: SwiftData predicates reject comparisons against the optional
        //    `watchedDate`, so the year filter stays in memory.
        var episodeDescriptor = FetchDescriptor<TVEpisode>(
            predicate: #Predicate { $0.isWatched && $0.seasonNumber > 0 }
        )
        episodeDescriptor.propertiesToFetch = [\.showID, \.seasonNumber, \.watchedDate, \.airDateValue, \.uniqueID, \.runtime]
        let watchedEpisodes = ((try? modelContext.fetch(episodeDescriptor)) ?? []).filter { episode in
            guard let watchedDate = episode.watchedDate else { return false }
            return watchedDate >= start && watchedDate < end
        }

        var episodeByID: [String: TVEpisode] = [:]
        for episode in watchedEpisodes {
            if let uniqueID = episode.uniqueID { episodeByID[uniqueID] = episode }
        }

        struct PatternAccumulator {
            var episodes = 0
            var days = Set<Date>()
            var weeks = Set<Int>()
            var perDay: [Date: Int] = [:]
            var immediate = 0
            var withinWeek = 0
            var lastWatched = Date.distantPast
            var latestSeason: Int?
            var latestSeasonWatchedAt = Date.distantPast
        }
        var patternAcc: [String: PatternAccumulator] = [:]
        // Ledger rows can contain the same episode twice (legacy sync/import
        // duplicates). One episode should only feed promptness/binge once.
        var seenPatternEpisodes = Set<String>()
        var showDayTaste: [String: (date: Date, taste: String)] = [:]

        func effectiveTaste(_ item: MediaItem, seasonNumber: Int?, showID: Int?) -> String {
            guard item.type == .tvShow, let seasonNumber else { return item.tasteValue }
            let resolvedShowID = showID ?? Int(item.id.split(separator: "_").last ?? "")
            guard let resolvedShowID else { return item.tasteValue }
            return seasonTaste["\(resolvedShowID)_\(seasonNumber)"] ?? item.tasteValue
        }

        func recordTaste(mediaID: String, day: Date, watchedAt: Date, taste: String) {
            let key = "\(mediaID)_\(day)"
            if let existing = showDayTaste[key], existing.date > watchedAt { return }
            showDayTaste[key] = (watchedAt, taste)
        }

        func recordPattern(
            mediaID: String,
            watchedAt: Date,
            airDate: Date?,
            episodeID: String?,
            seasonNumber: Int?
        ) {
            if let episodeID {
                let key = "\(mediaID)|\(episodeID)"
                guard seenPatternEpisodes.insert(key).inserted else { return }
            }
            var acc = patternAcc[mediaID] ?? PatternAccumulator()
            acc.episodes += 1
            let day = calendar.startOfDay(for: watchedAt)
            acc.days.insert(day)
            let weekParts = isoWeekCalendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: day)
            if let week = weekParts.weekOfYear, let year = weekParts.yearForWeekOfYear {
                acc.weeks.insert(year * 100 + week)
            }
            acc.perDay[day, default: 0] += 1
            if let airDate {
                let lag = calendar.dateComponents(
                    [.day],
                    from: calendar.startOfDay(for: airDate),
                    to: day
                ).day ?? -1
                if lag >= 0 && lag <= 3 { acc.immediate += 1 }
                if lag >= 0 && lag <= 7 { acc.withinWeek += 1 }
            }
            if let seasonNumber, watchedAt >= acc.latestSeasonWatchedAt {
                acc.latestSeason = seasonNumber
                acc.latestSeasonWatchedAt = watchedAt
            }
            acc.lastWatched = max(acc.lastWatched, watchedAt)
            patternAcc[mediaID] = acc
        }

        var activity: [Date: YearDayActivity] = [:]
        var watchedShowIDs = Set<Int>()
        var showDayCounts: [Int: [Date: Int]] = [:]
        var totalEpisodes = 0
        var totalSeriesMinutes = 0
        for episode in watchedEpisodes {
            guard let watchedDate = episode.watchedDate else { continue }
            if let showID = episode.showID, episodeEventMediaIDs.contains("tv_\(showID)") { continue }
            let day = calendar.startOfDay(for: watchedDate)
            var slot = activity[day] ?? .zero
            slot.episodes += 1
            slot.minutes += episode.runtime ?? 0
            totalSeriesMinutes += episode.runtime ?? 0
            activity[day] = slot
            totalEpisodes += 1
            if let showID = episode.showID {
                watchedShowIDs.insert(showID)
                showDayCounts[showID, default: [:]][day, default: 0] += 1
                if let item = itemByShowID[showID] {
                    let taste = effectiveTaste(item, seasonNumber: episode.seasonNumber, showID: showID)
                    recordTaste(mediaID: item.id, day: day, watchedAt: watchedDate, taste: taste)
                    recordPattern(
                        mediaID: item.id,
                        watchedAt: watchedDate,
                        airDate: episode.airDateValue,
                        episodeID: episode.uniqueID,
                        seasonNumber: episode.seasonNumber
                    )
                }
            }
        }

        // 2. Movies completed within the year.
        var movieDescriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.typeValue == "Movie" && $0.stateValue == "Completed" }
        )
        movieDescriptor.propertiesToFetch = MediaItem.thumbnailProperties
        let completedMovies = ((try? modelContext.fetch(movieDescriptor)) ?? []).filter { movie in
            guard let completedDate = movie.lastStateChangeDate else { return false }
            return completedDate >= start && completedDate < end
        }

        var titlesByDay: [Date: [YearWatchedTitle]] = [:]
        var totalMovies = 0
        var totalMovieMinutes = 0
        for movie in completedMovies {
            guard let completedDate = movie.lastStateChangeDate,
                  !eventMediaIDs.contains(movie.id) else { continue }
            let day = calendar.startOfDay(for: completedDate)
            var slot = activity[day] ?? .zero
            slot.movies += 1
            slot.minutes += movie.cachedRuntime ?? 0
            totalMovieMinutes += movie.cachedRuntime ?? 0
            activity[day] = slot
            totalMovies += 1
            titlesByDay[day, default: []].append(YearWatchedTitle(
                id: movie.persistentModelID,
                mediaID: movie.id,
                title: movie.title,
                posterURL: movie.effectivePosterURL,
                type: .movie,
                tasteValue: movie.tasteValue,
                episodeCount: 0
            ))
        }

        // 3. TV show metadata for titlesByDay + taste. Use full model fetches
        // here because partial SwiftData fetches are not reliable across the
        // supported macOS/Xcode runtimes for custom array-backed properties.
        for (showID, dayCounts) in showDayCounts {
            guard let item = itemByShowID[showID] else { continue }
            for (day, count) in dayCounts {
                titlesByDay[day, default: []].append(YearWatchedTitle(
                    id: item.persistentModelID,
                    mediaID: item.id,
                    title: item.title,
                    posterURL: item.effectivePosterURL,
                    type: .tvShow,
                    tasteValue: showDayTaste["\(item.id)_\(day)"]?.taste ?? item.tasteValue,
                    episodeCount: count
                ))
            }
        }

        var eventTitleData: [Date: [String: (item: MediaItem, episodeCount: Int)]] = [:]
        for event in events {
            guard let item = itemByMediaID[event.mediaID] else { continue }
            // A TV show must never carry a movie-shaped event. Ignore legacy rows so one
            // bogus import cannot add the show's entire runtime to a single day.
            if item.type == .tvShow, event.episodeID == nil { continue }
            let watchedAt = event.watchedAt
            guard watchedAt >= start && watchedAt < end else { continue }
            let day = calendar.startOfDay(for: watchedAt)
            let isTV = item.type == .tvShow || event.episodeID != nil
            let runtime = event.runtimeMinutes ?? (isTV ? item.cachedEpisodeRuntime : item.cachedRuntime) ?? 0
            let effectiveTasteValue: String
            if isTV, let episodeID = event.episodeID, let episode = episodeByID[episodeID] {
                effectiveTasteValue = effectiveTaste(item, seasonNumber: episode.seasonNumber, showID: episode.showID)
                recordPattern(
                    mediaID: event.mediaID,
                    watchedAt: watchedAt,
                    airDate: episode.airDateValue,
                    episodeID: event.episodeID ?? episode.uniqueID,
                    seasonNumber: episode.seasonNumber
                )
            } else {
                effectiveTasteValue = item.tasteValue
            }
            recordTaste(mediaID: event.mediaID, day: day, watchedAt: watchedAt, taste: effectiveTasteValue)
            var slot = activity[day] ?? .zero
            if isTV {
                slot.episodes += 1
                totalEpisodes += 1
                if let showID = Int(item.id.split(separator: "_").last ?? "") {
                    watchedShowIDs.insert(showID)
                }
            } else {
                slot.movies += 1
                totalMovies += 1
            }
            slot.minutes += runtime
            if isTV {
                totalSeriesMinutes += runtime
            } else {
                totalMovieMinutes += runtime
            }
            activity[day] = slot

            var entry = eventTitleData[day]?[event.mediaID] ?? (item, 0)
            if isTV { entry.episodeCount += 1 }
            eventTitleData[day, default: [:]][event.mediaID] = entry
        }
        for (day, entries) in eventTitleData {
            for entry in entries.values {
                titlesByDay[day, default: []].append(YearWatchedTitle(
                    id: entry.item.persistentModelID,
                    mediaID: entry.item.id,
                    title: entry.item.title,
                    posterURL: entry.item.effectivePosterURL,
                    type: entry.item.type ?? .movie,
                    tasteValue: showDayTaste["\(entry.item.id)_\(day)"]?.taste ?? entry.item.tasteValue,
                    episodeCount: entry.episodeCount
                ))
            }
        }

        var cycleDescriptor = FetchDescriptor<WatchCycle>()
        cycleDescriptor.propertiesToFetch = [\.mediaID, \.completedAt, \.stateRaw, \.isRewatch, \.isComplete]
        let cycles = (try? modelContext.fetch(cycleDescriptor)) ?? []
        let completedStates: Set<String> = [WatchCycleState.completed.rawValue]
        let completedRewatchCycles = cycles.filter { cycle in
            guard cycle.isRewatch,
                  cycle.isComplete || completedStates.contains(cycle.stateRaw),
                  let completedAt = cycle.completedAt else { return false }
            return completedAt >= start && completedAt < end
        }
        let rewatchGroups = Dictionary(grouping: completedRewatchCycles, by: \.mediaID)
        let titlesRewatched = Set(completedRewatchCycles.map(\.mediaID)).count
        let rewatchedTitles = rewatchGroups.compactMap { mediaID, groupedCycles -> YearRewatchedTitle? in
            guard let item = itemByMediaID[mediaID], let type = item.type else { return nil }
            return YearRewatchedTitle(
                id: item.persistentModelID,
                mediaID: mediaID,
                title: item.title,
                posterURL: item.effectivePosterURL,
                type: type,
                rewatchCount: groupedCycles.count
            )
        }
        .sorted {
            if $0.rewatchCount != $1.rewatchCount { return $0.rewatchCount > $1.rewatchCount }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }

        let watchedTVItems = itemByShowID.filter { watchedShowIDs.contains($0.key) }.values
        var releasedTitleIDs = Set<PersistentIdentifier>()
        for item in allItems where item.type == .movie {
            guard let releaseDate = item.releaseDate,
                  calendar.component(.year, from: releaseDate) == year else { continue }
            releasedTitleIDs.insert(item.persistentModelID)
        }

        // Only shows watched this year can feed the review, so scope this fetch
        // to them instead of loading every episode of every show in the library.
        let trackedShowIDs = watchedShowIDs
        struct SeasonCounts {
            var aired = 0
            var watchedAired = 0
        }
        var completionByMediaID: [String: (completion: Double, aired: Int, watched: Int)] = [:]
        if !trackedShowIDs.isEmpty {
            let completionState = signposter.beginInterval("completion")
            let showIDOptions = Set(trackedShowIDs.map { $0 as Int? })
            var releaseEpisodeDescriptor = FetchDescriptor<TVEpisode>(
                predicate: #Predicate { episode in
                    episode.showID != nil && showIDOptions.contains(episode.showID)
                }
            )
            releaseEpisodeDescriptor.propertiesToFetch = [
                \.showID, \.seasonNumber, \.airDate, \.airDateValue, \.isWatched, \.watchedDate
            ]
            let releaseEpisodes = (try? modelContext.fetch(releaseEpisodeDescriptor)) ?? []
            // One pass over the episodes: earliest air per show (for "premiered
            // this year") and aired/watched-aired counts per season (for the
            // completion credit). The old code filtered the whole array once per
            // watched show and parsed each air date inside that filter.
            var earliestAirByShow: [Int: Date] = [:]
            var airedBySeason: [Int: [Int: SeasonCounts]] = [:]
            for episode in releaseEpisodes {
                guard let showID = episode.showID,
                      let airDate = episode.airDateValue ?? DateUtils.parseDate(episode.airDate) else { continue }
                if earliestAirByShow[showID].map({ airDate < $0 }) ?? true {
                    earliestAirByShow[showID] = airDate
                }
                guard airDate <= cutoff else { continue }
                var counts = airedBySeason[showID]?[episode.seasonNumber] ?? SeasonCounts()
                counts.aired += 1
                if episode.isWatched, episode.watchedDate == nil || episode.watchedDate! <= cutoff {
                    counts.watchedAired += 1
                }
                airedBySeason[showID, default: [:]][episode.seasonNumber] = counts
            }

            // Share candidates are for shows that PREMIERED in the review
            // year, not established shows that merely aired a new season.
            for (showID, firstAir) in earliestAirByShow where calendar.component(.year, from: firstAir) == year {
                if let item = itemByShowID[showID] {
                    releasedTitleIDs.insert(item.persistentModelID)
                }
            }
            // Fallback for shows with no episode rows.
            for showID in trackedShowIDs where earliestAirByShow[showID] == nil {
                guard let item = itemByShowID[showID],
                      let releaseDate = item.releaseDate,
                      calendar.component(.year, from: releaseDate) == year else { continue }
                releasedTitleIDs.insert(item.persistentModelID)
            }

            // Completion is only read for titles that can appear on the share
            // card (watched and released this year), so skip the rest.
            let releasedMediaIDs = Set(
                titlesByDay.values.flatMap { $0 }
                    .filter { releasedTitleIDs.contains($0.id) }
                    .map(\.mediaID)
            )
            for (mediaID, acc) in patternAcc where releasedMediaIDs.contains(mediaID) {
                guard let season = acc.latestSeason,
                      let showID = Int(mediaID.split(separator: "_").last ?? "") else { continue }
                let counts = airedBySeason[showID]?[season] ?? SeasonCounts()
                let completion = counts.aired == 0 ? 1.0 : Double(counts.watchedAired) / Double(counts.aired)
                completionByMediaID[mediaID] = (completion, counts.aired, counts.watchedAired)
            }
            signposter.endInterval("completion", completionState)
        }
        let busiestDay = activity.max { $0.value.minutes < $1.value.minutes }.map { ($0.key, $0.value.minutes) }
        let titleWatchPatterns = Dictionary(uniqueKeysWithValues: patternAcc.map { mediaID, acc in
            let completion = completionByMediaID[mediaID]
            return (mediaID, YearTitleWatchPattern(
                episodeCount: acc.episodes,
                distinctDays: acc.days.count,
                distinctWeeks: acc.weeks.count,
                maxEpisodesInDay: acc.perDay.values.max() ?? 0,
                immediateCount: acc.immediate,
                withinWeekCount: acc.withinWeek,
                lastWatched: acc.lastWatched,
                completion: completion?.completion ?? 1.0,
                airedEpisodeCount: completion?.aired ?? 0,
                watchedAiredEpisodeCount: completion?.watched ?? 0
            ))
        })

        let result = YearInReview(
            year: year,
            activityByDay: activity,
            titlesByDay: titlesByDay,
            totalMinutes: activity.values.reduce(0) { $0 + $1.minutes },
            totalSeriesMinutes: totalSeriesMinutes,
            totalMovieMinutes: totalMovieMinutes,
            totalEpisodes: totalEpisodes,
            totalMovies: totalMovies,
            totalSeries: watchedTVItems.count,
            totalDaysWatched: activity.count,
            busiestDay: busiestDay,
            totalRewatches: completedRewatchCycles.count,
            titlesRewatched: titlesRewatched,
            rewatchedTitles: rewatchedTitles,
            titleWatchPatterns: titleWatchPatterns,
            releasedTitleIDs: releasedTitleIDs,
            releaseDateByMediaID: releaseDateByMediaID
        )
        await YearReviewCache.shared.setReview(result, containerID: containerID, year: year, container: modelContext.container)
        return result
    }
}
