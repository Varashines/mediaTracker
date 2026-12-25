import Foundation
import SwiftData

struct VisualPersonStat: Sendable, Codable, Equatable {
    let name: String
    let profileURL: String?
    let score: Double
    let count: Int
}

struct BarcodeSlice: Sendable, Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let tasteValue: String
    let themeColorHex: String?
}

struct LibraryStats: Sendable, Equatable {
    let totalWatchTimeMinutes: Int

    let totalMovies: Int
    let completedMovies: Int

    let totalTVShows: Int
    let completedTVShows: Int

    let totalEpisodesWatched: Int
    let totalRewatches: Int
    let titlesRewatched: Int
    let partialRewatches: Int

    // Genre DNA (for Radar Chart)
    let genreDNA: [(name: String, percentage: Double)]

    // Visual Hall of Fame (Highest Rated, min 5 titles)
    let topRatedActors: [VisualPersonStat]
    let topRatedCreators: [VisualPersonStat]
    let topRatedNetworks: [(name: String, score: Double)]
    let topRatedStudios: [(name: String, score: Double)]
    let topRatedLanguages: [(name: String, score: Double)]

    let lovedCount: Int
    let likedCount: Int
    let dislikedCount: Int
    let unratedCount: Int

    let barcodeData: [BarcodeSlice]

    // Passport personality
    let ratingPersonality: String
    let archetype: String
    let topGenre: String?
    let memberSince: Date?

    static func == (lhs: LibraryStats, rhs: LibraryStats) -> Bool {
        let genreMatches = lhs.genreDNA.count == rhs.genreDNA.count && zip(lhs.genreDNA, rhs.genreDNA).allSatisfy {
            $0.name == $1.name && $0.percentage == $1.percentage
        }
        let networkMatches = lhs.topRatedNetworks.count == rhs.topRatedNetworks.count && zip(lhs.topRatedNetworks, rhs.topRatedNetworks).allSatisfy {
            $0.name == $1.name && $0.score == $1.score
        }
        let studioMatches = lhs.topRatedStudios.count == rhs.topRatedStudios.count && zip(lhs.topRatedStudios, rhs.topRatedStudios).allSatisfy {
            $0.name == $1.name && $0.score == $1.score
        }
        let languageMatches = lhs.topRatedLanguages.count == rhs.topRatedLanguages.count && zip(lhs.topRatedLanguages, rhs.topRatedLanguages).allSatisfy {
            $0.name == $1.name && $0.score == $1.score
        }

        return lhs.totalWatchTimeMinutes == rhs.totalWatchTimeMinutes &&
            lhs.totalMovies == rhs.totalMovies &&
            lhs.completedMovies == rhs.completedMovies &&
            lhs.totalTVShows == rhs.totalTVShows &&
            lhs.completedTVShows == rhs.completedTVShows &&
            lhs.totalEpisodesWatched == rhs.totalEpisodesWatched &&
            lhs.totalRewatches == rhs.totalRewatches &&
            lhs.titlesRewatched == rhs.titlesRewatched &&
            lhs.partialRewatches == rhs.partialRewatches &&
            genreMatches &&
            lhs.topRatedActors == rhs.topRatedActors &&
            lhs.topRatedCreators == rhs.topRatedCreators &&
            networkMatches &&
            studioMatches &&
            languageMatches &&
            lhs.lovedCount == rhs.lovedCount &&
            lhs.likedCount == rhs.likedCount &&
            lhs.dislikedCount == rhs.dislikedCount &&
            lhs.unratedCount == rhs.unratedCount &&
            lhs.barcodeData == rhs.barcodeData &&
            lhs.ratingPersonality == rhs.ratingPersonality &&
            lhs.archetype == rhs.archetype &&
            lhs.topGenre == rhs.topGenre &&
            lhs.memberSince == rhs.memberSince
    }

    static let empty = LibraryStats(
        totalWatchTimeMinutes: 0,
        totalMovies: 0,
        completedMovies: 0,
        totalTVShows: 0,
        completedTVShows: 0,
        totalEpisodesWatched: 0,
        totalRewatches: 0,
        titlesRewatched: 0,
        partialRewatches: 0,
        genreDNA: [],
        topRatedActors: [],
        topRatedCreators: [],
        topRatedNetworks: [],
        topRatedStudios: [],
        topRatedLanguages: [],
        lovedCount: 0,
        likedCount: 0,
        dislikedCount: 0,
        unratedCount: 0,
        barcodeData: [],
        ratingPersonality: "",
        archetype: "",
        topGenre: nil,
        memberSince: nil
    )
}

struct CodableLibraryStats: Codable {
    struct NamePercentage: Codable {
        let name: String
        let percentage: Double
    }
    struct NameScore: Codable {
        let name: String
        let score: Double
    }
    let totalWatchTimeMinutes: Int
    let totalMovies: Int
    let completedMovies: Int
    let totalTVShows: Int
    let completedTVShows: Int
    let totalEpisodesWatched: Int
    let totalRewatches: Int
    let titlesRewatched: Int
    let partialRewatches: Int

    let genreDNA: [NamePercentage]
    let topRatedActors: [VisualPersonStat]
    let topRatedCreators: [VisualPersonStat]
    let topRatedNetworks: [NameScore]
    let topRatedStudios: [NameScore]
    let topRatedLanguages: [NameScore]

    let lovedCount: Int
    let likedCount: Int
    let dislikedCount: Int
    let unratedCount: Int

    let barcodeData: [BarcodeSlice]

    let ratingPersonality: String
    let archetype: String
    let topGenre: String?
    let memberSince: Date?

    init(_ stats: LibraryStats) {
        self.totalWatchTimeMinutes = stats.totalWatchTimeMinutes
        self.totalMovies = stats.totalMovies
        self.completedMovies = stats.completedMovies
        self.totalTVShows = stats.totalTVShows
        self.completedTVShows = stats.completedTVShows
        self.totalEpisodesWatched = stats.totalEpisodesWatched
        self.totalRewatches = stats.totalRewatches
        self.titlesRewatched = stats.titlesRewatched
        self.partialRewatches = stats.partialRewatches
        self.genreDNA = stats.genreDNA.map { NamePercentage(name: $0.name, percentage: $0.percentage) }
        self.topRatedActors = stats.topRatedActors
        self.topRatedCreators = stats.topRatedCreators
        self.topRatedNetworks = stats.topRatedNetworks.map { NameScore(name: $0.name, score: $0.score) }
        self.topRatedStudios = stats.topRatedStudios.map { NameScore(name: $0.name, score: $0.score) }
        self.topRatedLanguages = stats.topRatedLanguages.map { NameScore(name: $0.name, score: $0.score) }
        self.lovedCount = stats.lovedCount
        self.likedCount = stats.likedCount
        self.dislikedCount = stats.dislikedCount
        self.unratedCount = stats.unratedCount
        self.barcodeData = stats.barcodeData
        self.ratingPersonality = stats.ratingPersonality
        self.archetype = stats.archetype
        self.topGenre = stats.topGenre
        self.memberSince = stats.memberSince
    }

    func toLibraryStats() -> LibraryStats {
        LibraryStats(
            totalWatchTimeMinutes: totalWatchTimeMinutes,
            totalMovies: totalMovies,
            completedMovies: completedMovies,
            totalTVShows: totalTVShows,
            completedTVShows: completedTVShows,
            totalEpisodesWatched: totalEpisodesWatched,
            totalRewatches: totalRewatches,
            titlesRewatched: titlesRewatched,
            partialRewatches: partialRewatches,
            genreDNA: genreDNA.map { ($0.name, $0.percentage) },
            topRatedActors: topRatedActors,
            topRatedCreators: topRatedCreators,
            topRatedNetworks: topRatedNetworks.map { ($0.name, $0.score) },
            topRatedStudios: topRatedStudios.map { ($0.name, $0.score) },
            topRatedLanguages: topRatedLanguages.map { ($0.name, $0.score) },
            lovedCount: lovedCount,
            likedCount: likedCount,
            dislikedCount: dislikedCount,
            unratedCount: unratedCount,
            barcodeData: barcodeData,
            ratingPersonality: ratingPersonality,
            archetype: archetype,
            topGenre: topGenre,
            memberSince: memberSince
        )
    }
}

struct CachedStatsWrapper: Codable {
    let lastCalculationDate: Date
    let stats: CodableLibraryStats
}

@ModelActor
actor LibraryStatsActor {
    @MainActor private static var cachedLightStats: LibraryStats?
    @MainActor private static var cachedFullStats: LibraryStats?
    @MainActor private static var cachedContainers: (RawStatsContainer, TasteMapsContainer)?
    @MainActor private static var lastCalculation: Date?
    private let cacheTTL: TimeInterval = 3600  // 1 hour
    
    private static func getCacheURL(full: Bool) -> URL {
        let base = (try? StoreLocation.dataDirectory()) ?? URL.applicationSupportDirectory
        return base.appendingPathComponent(full ? "LibraryStatsCache_full.json" : "LibraryStatsCache_light.json")
    }

    private static func loadPersistentStats(full: Bool, cacheTTL: TimeInterval) -> (LibraryStats, Date)? {
        let url = getCacheURL(full: full)
        guard let data = try? Data(contentsOf: url),
              let wrapper = try? JSONDecoder().decode(CachedStatsWrapper.self, from: data) else {
            return nil
        }
        if Date().timeIntervalSince(wrapper.lastCalculationDate) < cacheTTL {
            return (wrapper.stats.toLibraryStats(), wrapper.lastCalculationDate)
        }
        return nil
    }

    private static func savePersistentStats(_ stats: LibraryStats, full: Bool, date: Date) {
        let url = getCacheURL(full: full)
        let wrapper = CachedStatsWrapper(lastCalculationDate: date, stats: CodableLibraryStats(stats))
        if let data = try? JSONEncoder().encode(wrapper) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func deletePersistentStats() {
        try? FileManager.default.removeItem(at: getCacheURL(full: true))
        try? FileManager.default.removeItem(at: getCacheURL(full: false))
    }

    @MainActor
    static func invalidateMemoryCache() {
        cachedLightStats = nil
        cachedFullStats = nil
        cachedContainers = nil
        lastCalculation = nil
        // File removal does not need the main actor. Keep it off the UI thread so
        // a media-state tick cannot stall the frame while deleting two cache files.
        Task.detached(priority: .utility) {
            deletePersistentStats()
        }
    }

    @MainActor
    static func clearCache() {
        invalidateMemoryCache()
    }

    func fetchStats(includeCinephileData: Bool = true, force: Bool = false) async throws -> LibraryStats {
        try Task.checkCancellation()
        if !force {
            let (cached, last) = await MainActor.run {
                if includeCinephileData {
                    (Self.cachedFullStats, Self.lastCalculation)
                } else {
                    (Self.cachedLightStats, Self.lastCalculation)
                }
            }
            if let cached = cached, let last = last, Date().timeIntervalSince(last) < cacheTTL {
                return cached
            }

            // Try load from persistent storage
            if let (persistentStats, lastCalcDate) = Self.loadPersistentStats(full: includeCinephileData, cacheTTL: cacheTTL) {
                await MainActor.run {
                    if includeCinephileData {
                        Self.cachedFullStats = persistentStats
                    } else {
                        Self.cachedLightStats = persistentStats
                    }
                    Self.lastCalculation = lastCalcDate
                }
                return persistentStats
            }
        }

        var statsContainer = RawStatsContainer()
        var tasteMaps = TasteMapsContainer()

        let hiddenSet = MediaFilterPredicates.hiddenStudiosSet()

        // Build source→target alias map so network/studio scoring matches hub grouping.
        let aliasEntities = (try? modelContext.fetch(FetchDescriptor<StudioAliasEntity>())) ?? []
        let aliasMap = DiscoverySyncService.buildSourceToTargetMap(from: aliasEntities)

        let batchSize = 500
        var offset = 0
        while true {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate<MediaItem> { !$0.isSoftDeleted }
            )
            descriptor.sortBy = [SortDescriptor(\.id)]
            descriptor.propertiesToFetch = [
                \.id, \.title, \.releaseDate,
                \.typeValue, \.stateValue, \.tasteValue, \.themeColorHex,
                \.lastInteractionDate, \.lastStateChangeDate, \.dateAdded,
                \.cachedGenres, \.cachedCreators, \.cachedLanguage, \.cachedNetwork,
                \.cachedRuntime, \.cachedEpisodeRuntime, \.cachedWatchedEpisodeCount,
                \.storedSmartBadgeLabel, \.storedIsUpcoming, \.storedCast, \.mood, \.cachedSeasonCount
            ]
            descriptor.fetchLimit = batchSize
            descriptor.fetchOffset = offset

            let items = try modelContext.fetch(descriptor)
            guard !items.isEmpty else { break }

            processBatch(items, stats: &statsContainer, taste: &tasteMaps, hiddenSet: hiddenSet, aliasMap: aliasMap)
            
            offset += batchSize
        }

        try Task.checkCancellation()

        var cycleDescriptor = FetchDescriptor<WatchCycle>()
        cycleDescriptor.propertiesToFetch = [\.mediaID, \.stateRaw, \.isRewatch, \.isComplete]
        let cycles = try modelContext.fetch(cycleDescriptor)
        let completedStates: Set<String> = [WatchCycleState.completed.rawValue]
        let completedRewatches = cycles.filter {
            $0.isRewatch && ($0.isComplete || completedStates.contains($0.stateRaw))
        }
        let partialRewatches = cycles.filter {
            $0.isRewatch && !$0.isComplete && (
                $0.stateRaw == WatchCycleState.active.rawValue ||
                $0.stateRaw == WatchCycleState.paused.rawValue ||
                $0.stateRaw == WatchCycleState.archived.rawValue
            )
        }

        let result = try await finalizeStats(
            stats: statsContainer,
            taste: tasteMaps,
            totalRewatches: completedRewatches.count,
            titlesRewatched: Set(completedRewatches.map(\.mediaID)).count,
            partialRewatches: partialRewatches.count
        )

        let calculationDate = Date()
        await MainActor.run {
            if includeCinephileData {
                Self.cachedFullStats = result
                Self.cachedContainers = nil  // Release intermediate containers after finalization
            } else {
                Self.cachedLightStats = result
                Self.cachedContainers = nil
            }
            Self.lastCalculation = calculationDate
        }

        Self.savePersistentStats(result, full: includeCinephileData, date: calculationDate)

        return result
    }

    // Taste Affinity Helpers

    private struct PersonInput: Sendable {
        let name: String
        let stats: CategoryStats
        let precomputedScore: Double
    }



    private struct RawStatsContainer {
        var watchTime = 0
        var movieCount = 0
        var movieCompleted = 0
        var tvCount = 0
        var tvCompleted = 0
        var tvWatchTime = 0
        var epWatched = 0
        var loved = 0
        var liked = 0
        var disliked = 0
        var unrated = 0
        var barcodeData: [BarcodeSlice] = []
        var earliestDateAdded: Date?
    }

    private struct TasteMapsContainer {
        var genreTaste: [String: CategoryStats] = [:]
        var networkTaste: [String: CategoryStats] = [:]
        var studioTaste: [String: CategoryStats] = [:]
        var actorTaste: [String: CategoryStats] = [:]
        var creatorTaste: [String: CategoryStats] = [:]
        var languageTaste: [String: CategoryStats] = [:]
    }

    private func processBatch(_ items: [MediaItem], stats: inout RawStatsContainer, taste: inout TasteMapsContainer, hiddenSet: Set<String>, aliasMap: [String: String] = [:]) {
        for item in items {
            let isCompleted = item.stateValue == "Completed"
            let tasteValue = item.tasteValue

            // Taste counts
            if let taste = TasteValue(rawValue: tasteValue) {
                switch taste {
                case .love: stats.loved += 1
                case .like: stats.liked += 1
                case .dislike: stats.disliked += 1
                case .none: stats.unrated += 1
                }
            }

            // Member since tracking
            if let dateAdded = item.dateAdded {
                if let earliest = stats.earliestDateAdded {
                    if dateAdded < earliest {
                        stats.earliestDateAdded = dateAdded
                    }
                } else {
                    stats.earliestDateAdded = dateAdded
                }
            }

            // Stats per type
            if item.type == .movie {
                stats.movieCount += 1
                if isCompleted {
                    stats.movieCompleted += 1
                    let runtime = item.cachedRuntime ?? 0
                    stats.watchTime += runtime
                }

                for c in item.cachedCreators {
                    // Directors/creators are excluded from displayCast, so there is no
                    // profileURL to lift from it — image resolution falls back to the
                    // PersonImageEntity cache populated during refresh.
                    TasteMath.updateTaste(&taste.creatorTaste, c, tasteValue, profileURL: nil)
                }
            } else if item.type == .tvShow {
                stats.tvCount += 1
                if isCompleted { stats.tvCompleted += 1 }
                
                let watchedEpisodes = item.cachedWatchedEpisodeCount ?? 0
                let episodeRuntime = item.cachedEpisodeRuntime ?? 0
                let runtime = watchedEpisodes > 0 && episodeRuntime > 0
                    ? episodeRuntime * watchedEpisodes
                    : (item.cachedRuntime ?? 0)
                stats.watchTime += runtime
                stats.tvWatchTime += runtime
                stats.epWatched += watchedEpisodes

                for c in item.cachedCreators {
                    TasteMath.updateTaste(&taste.creatorTaste, c, tasteValue, profileURL: nil)
                }
            }

            // Common traits (Volume & Quality)
            if item.stateValue != "Wishlist" || tasteValue != TasteValue.none.rawValue {
                let titleWeight = TasteMath.titleWeight(for: item)
                TasteMath.accumulateGenres(&taste.genreTaste, genres: item.cachedGenres, taste: tasteValue, weight: titleWeight)
                if let rawNetwork = item.cachedNetwork {
                    let networks = rawNetwork.commaSeparatedValues
                    for n in networks where !n.isEmpty {
                        // Group source names under their alias target so scoring
                        // matches the hub's grouped network/studio names.
                        let groupedName = aliasMap[n.lowercased()] ?? n
                        if !hiddenSet.contains(groupedName.lowercased()) {
                            if item.type == .movie {
                                TasteMath.updateTaste(&taste.studioTaste, groupedName, tasteValue, weight: titleWeight)
                            } else {
                                TasteMath.updateTaste(&taste.networkTaste, groupedName, tasteValue, weight: titleWeight)
                            }
                        }
                    }
                }
                if let lang = item.cachedLanguage {
                    TasteMath.updateTaste(&taste.languageTaste, lang, tasteValue, weight: titleWeight)
                }

                // Cast affinity — only top-billed cast (5 movie / 10 TV).
                // Support cast is deliberately excluded from Hall of Fame.
                let castLimit = item.type == .movie ? 5 : 10
                TasteMath.accumulateTopBilledCast(&taste.actorTaste, cast: item.displayCast, taste: tasteValue, limit: castLimit, weight: titleWeight)
            }

            // Barcode data for SpectrumView
            if stats.barcodeData.count < 200 {
                stats.barcodeData.append(BarcodeSlice(
                    id: item.id,
                    title: item.title,
                    tasteValue: tasteValue,
                    themeColorHex: item.themeColorHex
                ))
            }
        }
    }

    private func finalizeStats(
        stats: RawStatsContainer,
        taste: TasteMapsContainer,
        totalRewatches: Int,
        titlesRewatched: Int,
        partialRewatches: Int
    ) async throws -> LibraryStats {
        // 1. Process Genre DNA - Require minimum 10 titles watched, ranked strictly by Taste Affinity score
        let genreDNAMap = taste.genreTaste.compactMap { name, categoryStats -> (String, Double, Int)? in
            guard categoryStats.total >= 10, categoryStats.ratedCount >= 5 else { return nil }
            let tasteAffinityScore = categoryStats.affinity(cutoff: 5) * 100.0
            guard tasteAffinityScore > 0 else { return nil }
            return (name, tasteAffinityScore, categoryStats.total)
        }
        let genreDNA = genreDNAMap
            .sorted { TasteMath.compareByAffinityCountName(($0.1, $0.2, $0.0), ($1.1, $1.2, $1.0)) }
            .prefix(6)
            .map { ($0.0, $0.1) }

        // 2. Process Taste-based Rankings
        let mapTaste: ([String: CategoryStats]) -> [(String, Double)] = { statsMap in
            let affinityPairs = statsMap.compactMap { name, categoryStats -> (String, Double, Int)? in
                guard categoryStats.ratedCount >= 5 else { return nil }
                let score = categoryStats.affinity(cutoff: 5)
                return score > 0 ? (name, score, categoryStats.total) : nil
            }
            return affinityPairs
                .sorted { TasteMath.compareByAffinityCountName(($0.1, $0.2, $0.0), ($1.1, $1.2, $1.0)) }
                .prefix(6)
                .map { ($0.0, $0.1) }
        }

        // 3. Visual Stats Resolution (capped to limit API calls)
        let actorWithScore: [(String, CategoryStats, Double)] = taste.actorTaste.compactMap { name, val in
            let score = val.affinity(cutoff: 5)
            return score >= 0.25 ? (name, val, score) : nil
        }
        let topActors = actorWithScore.sorted { TasteMath.compareByAffinityCountName(($0.2, $0.1.total, $0.0), ($1.2, $1.1.total, $1.0)) }.prefix(10)

        let visualActors = try await resolvePeopleImages(people: topActors.map { PersonInput(name: $0.0, stats: $0.1, precomputedScore: $0.2) })

        let creatorWithScore: [(String, CategoryStats, Double)] = taste.creatorTaste.compactMap { name, val in
            let score = val.affinity(cutoff: 4)
            return score >= 0.25 ? (name, val, score) : nil
        }
        let topCreators = creatorWithScore.sorted { TasteMath.compareByAffinityCountName(($0.2, $0.1.total, $0.0), ($1.2, $1.1.total, $1.0)) }.prefix(10)

        let visualCreators = try await resolvePeopleImages(people: topCreators.map { PersonInput(name: $0.0, stats: $0.1, precomputedScore: $0.2) })

        // Actor-directors are kept in BOTH lists (no dedup) so people like
        // Jon Favreau / S.S. Rajamouli appear in Cast and Directors alike.
        let dedupedCreators = visualCreators
        let dedupedActors = visualActors

        let languageRankings = mapTaste(taste.languageTaste).map {
            (LanguageUtils.languageName(for: $0.0), $0.1)
        }

        let qualifyingGenres = taste.genreTaste.filter { $0.value.total >= 10 && $0.value.ratedCount >= 5 }
        let topGenre = qualifyingGenres
            .map { ($0.key, $0.value.affinity(cutoff: 5), $0.value.total) }
            .filter { $0.1 > 0 }
            .sorted { TasteMath.compareByAffinityCountName(($0.1, $0.2, $0.0), ($1.1, $1.2, $1.0)) }
            .first?.0

        let personality = computeRatingPersonality(loved: stats.loved, liked: stats.liked, disliked: stats.disliked, unrated: stats.unrated)
        let archetype = computeArchetype(
            totalMovies: stats.movieCount, completedMovies: stats.movieCompleted,
            totalTV: stats.tvCount, completedTV: stats.tvCompleted,
            loved: stats.loved, liked: stats.liked, disliked: stats.disliked,
            tvWatchTime: stats.tvWatchTime, totalWatchTime: stats.watchTime,
            topGenre: topGenre
        )

        return LibraryStats(
            totalWatchTimeMinutes: stats.watchTime,
            totalMovies: stats.movieCount,
            completedMovies: stats.movieCompleted,
            totalTVShows: stats.tvCount,
            completedTVShows: stats.tvCompleted,
            totalEpisodesWatched: stats.epWatched,
            totalRewatches: totalRewatches,
            titlesRewatched: titlesRewatched,
            partialRewatches: partialRewatches,
            genreDNA: Array(genreDNA),
            topRatedActors: dedupedActors,
            topRatedCreators: dedupedCreators,
            topRatedNetworks: mapTaste(taste.networkTaste),
            topRatedStudios: mapTaste(taste.studioTaste),
            topRatedLanguages: languageRankings,
            lovedCount: stats.loved,
            likedCount: stats.liked,
            dislikedCount: stats.disliked,
            unratedCount: stats.unrated,
            barcodeData: stats.barcodeData,
            ratingPersonality: personality,
            archetype: archetype,
            topGenre: topGenre,
            memberSince: stats.earliestDateAdded
        )
    }

    private func computeRatingPersonality(loved: Int, liked: Int, disliked: Int, unrated: Int) -> String {
        let rated = loved + liked + disliked
        guard rated > 0 else { return "Mystery Critic" }
        let lovedPct = Double(loved) / Double(rated)
        let dislikedPct = Double(disliked) / Double(rated)
        if lovedPct > 0.55 { return "Hopeless Romantic" }
        if dislikedPct > 0.25 { return "Harsh Critic" }
        if loved > 0 && liked > 0 && disliked == 0 { return "Enthusiast" }
        return "Balanced"
    }

    private func computeArchetype(totalMovies: Int, completedMovies: Int, totalTV: Int, completedTV: Int, loved: Int, liked: Int, disliked: Int, tvWatchTime: Int, totalWatchTime: Int, topGenre: String? = nil) -> String {
        let total = totalMovies + totalTV
        let completed = completedMovies + completedTV
        let completionRate = total > 0 ? Double(completed) / Double(total) : 0
        let rated = loved + liked + disliked
        let lovedPct = rated > 0 ? Double(loved) / Double(rated) : 0
        let dislikedPct = rated > 0 ? Double(disliked) / Double(rated) : 0
        let tvPct = totalWatchTime > 0 ? Double(tvWatchTime) / Double(totalWatchTime) : 0
        let genre = topGenre ?? ""

        // Whimsical suffix based on watching personality
        let suffix: String = {
            if total < 5 { return "Newcomer" }
            if completionRate > 0.9 && lovedPct > 0.5 { return "Connoisseur" }
            if dislikedPct > 0.25 { return "Critic" }
            if tvPct > 0.8 && totalTV > 20 { return "Binger" }
            if completionRate > 0.7 { return "Completionist" }
            if lovedPct > 0.6 { return "Enthusiast" }
            if total > 50 && completionRate < 0.3 { return "Collector" }
            if tvPct > 0.6 && totalTV > 10 { return "Streamer" }
            if total > 19 && completionRate < 0.5 { return "Explorer" }
            return "Enthusiast"
        }()

        if !genre.isEmpty {
            return "\(genre) \(suffix)"
        }
        return suffix
    }

    private func resolvePeopleImages(people: [PersonInput]) async throws -> [VisualPersonStat] {
        try Task.checkCancellation()

        // One batched resolve for the whole set — the chunked task group only
        // used to parallelize per-person DB fetches, which are now a single pass.
        let imageMap = PersonImageResolver.resolveAll(for: people.map(\.name), in: modelContext)

        let results: [VisualPersonStat] = people.map { input in
            VisualPersonStat(
                name: input.name,
                profileURL: input.stats.profileURL ?? imageMap[input.name],
                score: input.precomputedScore,
                count: input.stats.total
            )
        }

        return results.sorted { TasteMath.compareByAffinityCountName(($0.score, $0.count, $0.name), ($1.score, $1.count, $1.name)) }
    }
}
