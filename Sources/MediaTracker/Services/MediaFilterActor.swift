import Foundation
import SwiftData
import os

@ModelActor
actor MediaFilterActor {
    /// Instruments signposter for search refinement profiling —
    /// visible in Instruments' os_signpost track (subsystem com.mediaTracker).
    static let searchSignposter = OSSignposter(subsystem: "com.mediaTracker", category: "searchRefinement")
    /// Signposter for the main library filter/sort path (category "library").
    static let librarySignposter = OSSignposter(subsystem: "com.mediaTracker", category: "library")

    /// Cache for the library ID set: search re-requests it with the current
    /// MediaStateService version so keystroke bursts reuse one fetch.
    private var libraryIDCache: (version: Int, ids: Set<String>)?
    /// Pick of the Day is deterministic for a day + library/taste version.
    var pickOfTheDayCache: (dayOfYear: Int, libraryVersion: Int, tasteVersion: Int, picks: [MediaThumbnailMetadata])?

    /// Whole-Home payload reuse. Home reloads on every filter send (initial load,
    /// category switch, wake, sync tick); without this, each one re-ran the
    /// multi-scan candidate pass. Keyed on the library token plus the day and
    /// taste version, which are the only other inputs that change the rails.
    struct HomeResultCacheKey: Equatable {
        let libraryVersion: Int
        let day: Date
        let tasteVersion: Int
    }
    var homeResultCache: (key: HomeResultCacheKey, result: PaginatedResult)?

    /// Filter-parameter identity for count / refined-order caches.
    private struct FilterCacheKey: Hashable {
        let category: NavigationCategory
        let searchText: String
        let sortOrder: SortOrder
        let network: [String]
        let language: [String]
        let genre: [String]
        let year: [String]
        let state: [String]
        let badge: String?
        let provider: [String]
        let groupBy: GroupBy
        let collectionID: UUID?
    }

    private var searchPayloadCache: [String: SearchPayload] = [:]
    private var searchPayloadCacheOrder: [String] = []
    private var searchPayloadCacheVersion: Int = -1
    private let maxCachedSearchPayloads = 5_000
    private let maxCachedTitleCandidates = 20_000
    private struct TitleCandidateCacheKey: Hashable {
        let category: NavigationCategory
        let badge: String?
        let language: [String]
        let version: Int
    }

    private typealias TitleCandidateEntry = (id: String, title: String, words: [String], trigrams: Set<String>)
    private var titleCandidateCache: [TitleCandidateCacheKey: [TitleCandidateEntry]] = [:]
    /// Multi-slot caches so alternating filters don't thrash a single entry.
    private var refinedOrderCacheByKey: [FilterCacheKey: (version: Int, ids: [String], totalCount: Int)] = [:]
    private var sqlCountCacheByKey: [FilterCacheKey: (version: Int, count: Int)] = [:]
    /// Least-recently-used order for the slots above (oldest first). A Dictionary
    /// has no stable order, so `keys.first` could evict the entry just used.
    private var refinedOrderAccessOrder: [FilterCacheKey] = []
    private var sqlCountAccessOrder: [FilterCacheKey] = []
    /// Finished grouped payloads. Grouped browsing deliberately ignores
    /// `fetchLimit` (every group must be complete), so it used to drain and
    /// convert the whole library on every visit. The cache key already carries
    /// `groupBy`, so toggling grouping keeps separate slots.
    private var groupedResultCacheByKey: [FilterCacheKey: (version: Int, result: PaginatedResult)] = [:]
    private var groupedResultAccessOrder: [FilterCacheKey] = []
    private let filterCacheSlotLimit = 2

    private func makeFilterCacheKey(
        category: NavigationCategory,
        searchText: String,
        sortOrder: SortOrder,
        network: [String],
        language: [String],
        genre: [String],
        year: [String],
        state: [String],
        badge: String?,
        provider: [String],
        groupBy: GroupBy,
        collectionID: UUID?
    ) -> FilterCacheKey {
        FilterCacheKey(
            category: category, searchText: searchText, sortOrder: sortOrder,
            network: network, language: language, genre: genre, year: year,
            state: state, badge: badge, provider: provider,
            groupBy: groupBy, collectionID: collectionID
        )
    }

    /// Version-keyed payload cache. `payloadVersion == nil` skips the cache.
    /// Pass `fullRefreshToken` so single-item sync ticks don't wipe every payload;
    /// call `invalidateSearchPayload(for:)` when one row's searchable fields change.
    private func cachedSearchPayload(for item: MediaItem, version: Int?) -> SearchPayload {
        guard let version else { return item.searchPayload }
        if searchPayloadCacheVersion != version {
            searchPayloadCache.removeAll(keepingCapacity: true)
            searchPayloadCacheOrder.removeAll(keepingCapacity: true)
            searchPayloadCacheVersion = version
        }
        if let hit = searchPayloadCache[item.id] { return hit }
        let payload = item.searchPayload
        if searchPayloadCacheOrder.count >= maxCachedSearchPayloads {
            let oldest = searchPayloadCacheOrder.removeFirst()
            searchPayloadCache.removeValue(forKey: oldest)
        }
        searchPayloadCache[item.id] = payload
        searchPayloadCacheOrder.append(item.id)
        return payload
    }

    /// Drop one item's cached payload after a single-item metadata/state change.
    func invalidateSearchPayload(for itemID: String) {
        searchPayloadCache.removeValue(forKey: itemID)
        searchPayloadCacheOrder.removeAll { $0 == itemID }
        titleCandidateCache.removeAll()
    }

    func purgeMemoryCaches() {
        searchPayloadCache.removeAll()
        searchPayloadCacheOrder.removeAll()
        titleCandidateCache.removeAll()
        refinedOrderCacheByKey.removeAll()
        refinedOrderAccessOrder.removeAll()
        sqlCountCacheByKey.removeAll()
        sqlCountAccessOrder.removeAll()
        groupedResultCacheByKey.removeAll()
        groupedResultAccessOrder.removeAll()
        homeResultCache = nil
        libraryIDCache = nil
    }

    /// Marks `key` as most recently used.
    private func recordAccess(_ key: FilterCacheKey, in order: inout [FilterCacheKey]) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func evictRefinedOrderCacheIfNeeded() {
        while refinedOrderCacheByKey.count > filterCacheSlotLimit {
            guard !refinedOrderAccessOrder.isEmpty else { break }
            refinedOrderCacheByKey.removeValue(forKey: refinedOrderAccessOrder.removeFirst())
        }
    }

    private func evictSQLCountCacheIfNeeded() {
        while sqlCountCacheByKey.count > filterCacheSlotLimit {
            guard !sqlCountAccessOrder.isEmpty else { break }
            sqlCountCacheByKey.removeValue(forKey: sqlCountAccessOrder.removeFirst())
        }
    }

    private func evictGroupedResultCacheIfNeeded() {
        while groupedResultCacheByKey.count > filterCacheSlotLimit {
            guard !groupedResultAccessOrder.isEmpty else { break }
            groupedResultCacheByKey.removeValue(forKey: groupedResultAccessOrder.removeFirst())
        }
    }

    func fetchItemsPreservingOrder(_ ids: [String]) throws -> [MediaItem] {
        guard !ids.isEmpty else { return [] }
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { ids.contains($0.id) }
        )
        descriptor.propertiesToFetch = MediaItem.thumbnailProperties
        let fetched = try modelContext.fetch(descriptor)
        let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    func filterAndSort(
        category: NavigationCategory,
        searchText: String,
        sortOrder: SortOrder,
        network: [String],
        language: [String],
        genre: [String] = [],
        year: [String] = [],
        state: [MediaState] = [],
        badge: String? = nil,
        provider: [String] = [],
        groupBy: GroupBy = .none,
        collectionID: UUID? = nil,
        limit: Int = 40,
        offset: Int = 0,
        pageOnly: Bool = false,
        libraryVersion: Int? = nil,
        payloadVersion: Int? = nil
    ) async throws -> PaginatedResult {
        let signpostState = Self.librarySignposter.beginInterval("filterAndSort")
        defer { Self.librarySignposter.endInterval("filterAndSort", signpostState) }
        let diagnosticsEnabled = AppConfiguration.current.isEnabled(.libraryQueryDiagnostics)
        let startedAt = diagnosticsEnabled ? Date() : nil
        let now = Date()
        let searchTokens = SearchScorer.tokenize(searchText)
        let processedSearch = searchTokens.joined(separator: " ")
        // Search candidates are built as a union of SQL field matches and a
        // lightweight fuzzy-title pass, preserving both AND and OR semantics.
        let searchToken = ""
        // Pre-compute filter values for Swift-level refinement
        let stateValues = state.map(\.rawValue)

        let cacheKey = makeFilterCacheKey(
            category: category, searchText: searchText, sortOrder: sortOrder,
            network: network, language: language, genre: genre, year: year,
            state: stateValues, badge: badge, provider: provider,
            groupBy: groupBy, collectionID: collectionID
        )

        // Home category uses its own queries — skip the general fetch entirely
        if category == .home {
            return try await processHomeCategory(now: now, totalCount: 0, libraryVersion: libraryVersion)
        }

        // Cached grouped payload. The first visit drains the library (groups must
        // be complete); a repeat visit at the same library version is a lookup.
        // `pageOnly` still has to honour the ungrouped contract — Load More only
        // consumes `displayed` — so it slices the cached order and returns no groups.
        if groupBy != .none, let libraryVersion,
           let cached = groupedResultCacheByKey[cacheKey],
           cached.version == libraryVersion {
            recordAccess(cacheKey, in: &groupedResultAccessOrder)
            guard pageOnly else { return cached.result }
            let start = min(offset, cached.result.displayed.count)
            let end = min(start + limit, cached.result.displayed.count)
            return PaginatedResult(
                displayed: start < end ? Array(cached.result.displayed[start..<end]) : [],
                featuredUpcoming: [],
                recentlyAdded: [],
                homeContinueWatching: [],
                grouped: [],
                pickOfTheDay: [],
                recommendations: [],
                totalCount: cached.result.totalCount
            )
        }

        // Page-only Load More: slice the refined order from the last full run.
        // Callers only read `displayed` — skip count, recently-added, and grouping.
        // Only safe when `groupBy == .none`; grouped pageOnly falls through to the full path.
        if pageOnly, groupBy == .none,
           let cache = refinedOrderCacheByKey[cacheKey],
           cache.version == libraryVersion {
            recordAccess(cacheKey, in: &refinedOrderAccessOrder)
            let start = min(offset, cache.ids.count)
            let end = min(start + limit, cache.ids.count)
            let pageIDs = start < end ? Array(cache.ids[start..<end]) : []
            let pageItems = try fetchItemsPreservingOrder(pageIDs)
            return PaginatedResult(
                displayed: pageItems.map { toMetadata($0) },
                featuredUpcoming: [],
                recentlyAdded: [],
                homeContinueWatching: [],
                grouped: [],
                pickOfTheDay: [],
                recommendations: [],
                totalCount: cache.totalCount
            )
        }

        // 1. Handle collection override first
        var smartRules: [SmartRule] = []
        var smartMatchAny = false
        var basePredicate: Predicate<MediaItem>

        if let cid = collectionID {
            let colDescriptor = FetchDescriptor<MediaCollection>(predicate: #Predicate { $0.id == cid })
            if let collection = try? modelContext.fetch(colDescriptor).first {
                if collection.isSmart {
                    let ruleSet = collection.smartRuleSet
                    smartRules = ruleSet.rules
                    smartMatchAny = ruleSet.matchAny
                    basePredicate = MediaFilterPredicates.buildFilteredPredicate(
                        category: category, searchToken: searchToken, stateValue: nil, badge: badge, language: nil
                    )
                } else {
                    let itemIDs = collection.items.compactMap { $0.id }
                    if itemIDs.isEmpty {
                        basePredicate = #Predicate<MediaItem> { _ in false }
                    } else {
                        basePredicate = MediaFilterPredicates.buildManualCollectionPredicate(
                            itemIDs: itemIDs, stateValue: nil
                        )
                    }
                }
            } else {
                basePredicate = MediaFilterPredicates.buildFilteredPredicate(
                    category: category, searchToken: searchToken, stateValue: nil, badge: badge, language: nil
                )
            }
        } else {
            basePredicate = MediaFilterPredicates.buildFilteredPredicate(
                category: category, searchToken: searchToken, stateValue: nil, badge: badge, language: nil
            )
        }

        let indexedFacetIDs = indexedFacetItemIDs(
            network: network,
            genre: genre,
            provider: provider
        )
        let canUseIndexedFacetFetch: Bool = {
            guard let indexedFacetIDs,
                  indexedFacetIDs.count <= LibraryScanLimits.indexedFacetCandidateLimit,
                  collectionID == nil,
                  smartRules.isEmpty,
                  processedSearch.isEmpty,
                  category == .all || category == .movie || category == .tvShow else { return false }
            return true
        }()

        // Fetch only fields needed for refinement/scoring; visible pages are
        // hydrated with the full thumbnail projection afterward.
        let needsSwiftRefinement = !network.isEmpty ||
                                   !language.isEmpty ||
                                   !genre.isEmpty ||
                                   !year.isEmpty ||
                                   !stateValues.isEmpty ||
                                   !provider.isEmpty ||
                                   category == .releaseRadar ||
                                   category == .quickBites ||
                                   category == .onThisWeek ||
                                   !smartRules.isEmpty ||
                                   !processedSearch.isEmpty

        let searchCandidateIDs = try searchCandidateIDs(
            category: category,
            tokens: searchTokens,
            badge: badge,
            language: language,
            collectionID: collectionID,
            basePredicate: basePredicate,
            libraryVersion: libraryVersion
        )

        var descriptor: FetchDescriptor<MediaItem>
        if let searchCandidateIDs {
            let candidateIDs = Array(searchCandidateIDs)
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.isSoftDeleted == false && candidateIDs.contains($0.id)
                }
            )
        } else if canUseIndexedFacetFetch, let indexedFacetIDs {
            let itemIDs = Array(indexedFacetIDs)
            let languageValues = language.map { $0.lowercased() }
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.isSoftDeleted == false &&
                    itemIDs.contains($0.id) &&
                    (languageValues.isEmpty ||
                     ($0.cachedLanguage != nil && languageValues.contains($0.cachedLanguage!))) &&
                    (stateValues.isEmpty || stateValues.contains($0.stateValue))
                }
            )
        } else {
            descriptor = FetchDescriptor(predicate: basePredicate)
        }
        if !processedSearch.isEmpty {
            descriptor.propertiesToFetch = MediaItem.searchRefinementProperties
        } else if needsSwiftRefinement {
            descriptor.propertiesToFetch = refinementProperties(
                category: category,
                network: network,
                language: language,
                genre: genre,
                year: year,
                stateValues: stateValues,
                badge: badge,
                provider: provider,
                groupBy: groupBy,
                hasSmartRules: !smartRules.isEmpty,
                sortOrder: sortOrder
            )
        } else {
            descriptor.propertiesToFetch = MediaItem.thumbnailProperties
        }
        applySortOrder(to: &descriptor, category: category, sortOrder: sortOrder, badge: badge)

        if !needsSwiftRefinement && groupBy == .none {
            descriptor.fetchLimit = limit
            descriptor.fetchOffset = offset
        }

        try Task.checkCancellation()
        var results: [MediaItem] = []
        if canUseIndexedFacetFetch, let indexedFacetIDs {
            results = try fetchIndexedFacetItems(
                ids: indexedFacetIDs,
                language: language,
                stateValues: stateValues,
                properties: descriptor.propertiesToFetch
            )
        } else if !needsSwiftRefinement && groupBy == .none {
            results = try modelContext.fetch(descriptor)
        } else {
            // Swift-level refinement must inspect the complete candidate set. A fixed
            // cap silently changed search results and totals, so drain bounded batches
            // until the store is exhausted while retaining cancellation between batches.
            let batchSize = LibraryScanLimits.refinementBatchSize
            results = try fetchAllBatches(descriptor, batchSize: batchSize)
        }

        try Task.checkCancellation()
        // 2. Swift-Level Refinement — all filters handled in Swift (cachedGenres is transformable,
        // not safe in #Predicate). buildFilteredPredicate only applies category + search.
        let candidateCount = results.count
        results = try refineResults(
            results,
            network: network,
            language: language,
            genre: genre,
            year: year,
            state: state,
            badge: badge,
            provider: provider,
            searchText: processedSearch,
            category: category,
            smartRules: smartRules,
            smartMatchAny: smartMatchAny,
            appliesCategoryFilter: canUseIndexedFacetFetch,
            libraryVersion: libraryVersion,
            payloadVersion: payloadVersion
        )
        if canUseIndexedFacetFetch {
            results = sortIndexedFacetResults(results, sortOrder: sortOrder, badge: badge)
        }

        let totalCount: Int
        if needsSwiftRefinement || groupBy != .none {
            totalCount = results.count
            // Remember full refined order for subsequent pageOnly Load More slices.
            if groupBy == .none, let libraryVersion {
                refinedOrderCacheByKey[cacheKey] = (
                    version: libraryVersion,
                    ids: results.map(\.id),
                    totalCount: totalCount
                )
                recordAccess(cacheKey, in: &refinedOrderAccessOrder)
                evictRefinedOrderCacheIfNeeded()
            }
        } else if let libraryVersion,
                  let cached = sqlCountCacheByKey[cacheKey],
                  cached.version == libraryVersion {
            recordAccess(cacheKey, in: &sqlCountAccessOrder)
            totalCount = cached.count
        } else {
            let counted = (try? modelContext.fetchCount(FetchDescriptor<MediaItem>(predicate: basePredicate))) ?? results.count
            totalCount = counted
            if let libraryVersion {
                sqlCountCacheByKey[cacheKey] = (version: libraryVersion, count: counted)
                recordAccess(cacheKey, in: &sqlCountAccessOrder)
                evictSQLCountCacheIfNeeded()
            }
        }

        if needsSwiftRefinement && groupBy != .none {
            results = try fetchItemsPreservingOrder(results.map(\.id))
        }

        if needsSwiftRefinement && groupBy == .none {
            let start = min(offset, results.count)
            let end = min(start + limit, results.count)
            let pageIDs = results[start..<end].map(\.id)
            results = try fetchItemsPreservingOrder(pageIDs)
        }

        var featuredUpcoming: [MediaThumbnailMetadata] = []

        // 3. Specialized Logic
        if category == .upcoming && collectionID == nil {
            featuredUpcoming = results.prefix(15).map { toMetadata($0) }
            results = Array(results.dropFirst(results.count > 15 ? 15 : 0))
        }

        // 4. Build display metadata exactly once, then bucket the finished rows.
        // The old path converted every item inside grouping and again for
        // `displayed`, so grouped browsing paid `toMetadata` twice per row.
        let displayedMetadata = results.map { toMetadata($0) }
        // Grouping Logic — Load More only consumes `displayed`.
        let finalGroupedItems: [(String, [MediaThumbnailMetadata])]
        if pageOnly || groupBy == .none {
            finalGroupedItems = []
        } else {
            finalGroupedItems = groupDisplayMetadata(
                displayedMetadata,
                keys: results.map { groupingKey(for: $0, groupBy: groupBy) },
                groupBy: groupBy
            )
        }

        // 5. Fetch Recently Added (skip for home — it uses its own queries; skip page-only)
        let recentAddedItems: [MediaThumbnailMetadata]
        if pageOnly || category == .home {
            recentAddedItems = []
        } else if category == .all && searchText.isEmpty && network.isEmpty {
            recentAddedItems = fetchRecentlyAdded(category: category)
        } else {
            recentAddedItems = []
        }

        let paginatedResult = PaginatedResult(
            displayed: displayedMetadata,
            featuredUpcoming: featuredUpcoming,
            recentlyAdded: recentAddedItems,
            homeContinueWatching: [],
            grouped: finalGroupedItems,
            pickOfTheDay: [],
            recommendations: [],
            totalCount: totalCount
        )
        if groupBy != .none, !pageOnly, let libraryVersion {
            groupedResultCacheByKey[cacheKey] = (version: libraryVersion, result: paginatedResult)
            recordAccess(cacheKey, in: &groupedResultAccessOrder)
            evictGroupedResultCacheIfNeeded()
        }
        if let startedAt {
            let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
            AppLogger.debug(
                "Filter query category=\(category.rawValue) refined=\(needsSwiftRefinement) candidates=\(candidateCount) displayed=\(paginatedResult.displayed.count) total=\(totalCount) duration=\(elapsedMilliseconds)ms",
                logger: AppLogger.performance
            )
        }
        return paginatedResult
    }

    private func refinementProperties(
        category: NavigationCategory,
        network: [String],
        language: [String],
        genre: [String],
        year: [String],
        stateValues: [String],
        badge: String?,
        provider: [String],
        groupBy: GroupBy,
        hasSmartRules: Bool,
        sortOrder: SortOrder
    ) -> [PartialKeyPath<MediaItem>] {
        if hasSmartRules || (category != .all && category != .movie && category != .tvShow) {
            return MediaItem.refinementProperties
        }

        var paths: [PartialKeyPath<MediaItem>] = [\.id, \.typeValue, \.isSoftDeleted]
        if !network.isEmpty { paths.append(\.cachedNetwork) }
        if !language.isEmpty { paths.append(\.cachedLanguage) }
        if !genre.isEmpty { paths.append(\.cachedGenres) }
        if !year.isEmpty { paths.append(\.releaseDate) }
        if !stateValues.isEmpty { paths.append(\.stateValue) }
        if badge != nil { paths.append(\.storedSmartBadgeLabel) }
        if !provider.isEmpty { paths.append(\.cachedWatchProviders) }
        if badge == SmartBadge.premiere.rawValue {
            paths.append(\.cachedNextAiringDate)
        } else {
            switch sortOrder {
            case .alphabetical: break
            case .newestRelease: paths.append(\.releaseDate)
            case .recentlyAdded: paths.append(\.dateAdded)
            case .recentInteraction: paths.append(\.lastInteractionDate)
            }
        }

        switch groupBy {
        case .genre: paths.append(\.cachedGenres)
        case .language: paths.append(\.cachedLanguage)
        case .network: paths.append(\.cachedNetwork)
        case .year, .dayOfWeek: paths.append(\.releaseDate)
        case .category: paths.append(\.stateValue)
        case .watchProvider: paths.append(\.cachedWatchProviders)
        case .none: break
        }
        return paths
    }

    private func fetchIndexedFacetItems(
        ids: Set<String>,
        language: [String],
        stateValues: [String],
        properties: [PartialKeyPath<MediaItem>]
    ) throws -> [MediaItem] {
        let allIDs = Array(ids)
        let languageValues = language.map { $0.lowercased() }
        let chunkSize = LibraryScanLimits.refinementBatchSize
        var items: [MediaItem] = []
        for start in stride(from: 0, to: allIDs.count, by: chunkSize) {
            let slice = Array(allIDs[start..<min(start + chunkSize, allIDs.count)])
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate {
                $0.isSoftDeleted == false &&
                slice.contains($0.id) &&
                (languageValues.isEmpty ||
                 ($0.cachedLanguage != nil && languageValues.contains($0.cachedLanguage!))) &&
                (stateValues.isEmpty || stateValues.contains($0.stateValue))
            })
            var fetched = descriptor
            fetched.propertiesToFetch = properties
            items.append(contentsOf: try modelContext.fetch(fetched))
        }
        return items
    }

    private func sortIndexedFacetResults(
        _ items: [MediaItem],
        sortOrder: SortOrder,
        badge: String?
    ) -> [MediaItem] {
        func descending<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool {
            switch (lhs, rhs) {
            case (let l?, let r?): return l > r
            case (nil, nil): return false
            case (nil, _): return false
            case (_, nil): return true
            }
        }
        func forward<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool {
            switch (lhs, rhs) {
            case (let l?, let r?): return l < r
            case (nil, nil): return false
            case (nil, _): return true
            case (_, nil): return false
            }
        }

        return items.sorted { lhs, rhs in
            if badge == SmartBadge.premiere.rawValue {
                if forward(lhs.cachedNextAiringDate, rhs.cachedNextAiringDate) { return true }
                if forward(rhs.cachedNextAiringDate, lhs.cachedNextAiringDate) { return false }
            } else {
                switch sortOrder {
                case .alphabetical: break
                case .newestRelease:
                    if descending(lhs.releaseDate, rhs.releaseDate) { return true }
                    if descending(rhs.releaseDate, lhs.releaseDate) { return false }
                case .recentlyAdded:
                    if descending(lhs.dateAdded, rhs.dateAdded) { return true }
                    if descending(rhs.dateAdded, lhs.dateAdded) { return false }
                case .recentInteraction:
                    if descending(lhs.lastInteractionDate, rhs.lastInteractionDate) { return true }
                    if descending(rhs.lastInteractionDate, lhs.lastInteractionDate) { return false }
                }
            }
            if forward(lhs.title, rhs.title) { return true }
            if forward(rhs.title, lhs.title) { return false }
            return forward(lhs.id, rhs.id)
        }
    }

    /// Drains a query completely in bounded batches. Used wherever a fixed candidate
    /// cap would silently change visible results or totals.
    func fetchAllBatches(
        _ descriptor: FetchDescriptor<MediaItem>,
        batchSize: Int = LibraryScanLimits.refinementBatchSize
    ) throws -> [MediaItem] {
        var items: [MediaItem] = []
        var fetchOffset = 0
        while true {
            try Task.checkCancellation()
            var batchDescriptor = descriptor
            batchDescriptor.fetchLimit = batchSize
            batchDescriptor.fetchOffset = fetchOffset
            let batch = try modelContext.fetch(batchDescriptor)
            items.append(contentsOf: batch)
            if batch.count < batchSize { break }
            fetchOffset += batch.count
        }
        return items
    }

    /// Returns a complete candidate superset for search. SQLite covers direct
    /// field substring matches; a lightweight title pass preserves fuzzy trigram
    /// matches. Collections keep the established full-refinement path because
    /// their membership predicate cannot be combined with search here.
    private func searchCandidateIDs(
        category: NavigationCategory,
        tokens: [String],
        badge: String?,
        language: [String],
        collectionID: UUID?,
        basePredicate: Predicate<MediaItem>,
        libraryVersion: Int?
    ) throws -> Set<String>? {
        guard !tokens.isEmpty, collectionID == nil else { return nil }
        var ids: Set<String> = []
        let languageFilter = language.count == 1 ? language.first : nil

        for token in tokens {
            let predicate = MediaFilterPredicates.buildFilteredPredicate(
                category: category,
                searchToken: token,
                stateValue: nil,
                badge: badge,
                language: languageFilter
            )
            var descriptor = FetchDescriptor<MediaItem>(predicate: predicate)
            descriptor.propertiesToFetch = [\.id]
            for item in try modelContext.fetch(descriptor) { ids.insert(item.id) }
        }

        let cacheKey: TitleCandidateCacheKey?
        if let libraryVersion {
            cacheKey = TitleCandidateCacheKey(
                category: category,
                badge: badge,
                language: language,
                version: libraryVersion
            )
        } else {
            cacheKey = nil
        }
        let scorer = SearchScorer(tokens: tokens)
        if let cacheKey, let cached = titleCandidateCache[cacheKey] {
            for entry in cached where scorer.hasTitleMatch(
                entry.title,
                words: entry.words,
                titleTrigrams: entry.trigrams
            ) {
                ids.insert(entry.id)
            }
        } else {
            var descriptor = FetchDescriptor<MediaItem>(predicate: basePredicate)
            descriptor.propertiesToFetch = [\.id, \.title]
            descriptor.sortBy = [SortDescriptor<MediaItem>(\.id, order: .forward)]
            let batchSize = LibraryScanLimits.refinementBatchSize
            var offset = 0
            var cacheableEntries: [TitleCandidateEntry] = []
            var canCache = true

            while true {
                try Task.checkCancellation()
                var batchDescriptor = descriptor
                batchDescriptor.fetchLimit = batchSize
                batchDescriptor.fetchOffset = offset
                let batch = try modelContext.fetch(batchDescriptor)
                for item in batch {
                    let title = item.title.lowercased()
                    let entry = (
                        id: item.id,
                        title: title,
                        words: title.split(separator: " ").map(String.init),
                        trigrams: SearchPayload.trigrams(of: title)
                    )
                    if canCache {
                        cacheableEntries.append(entry)
                        if cacheableEntries.count > maxCachedTitleCandidates {
                            canCache = false
                            cacheableEntries.removeAll()
                        }
                    }
                    if scorer.hasTitleMatch(
                        entry.title,
                        words: entry.words,
                        titleTrigrams: entry.trigrams
                    ) {
                        ids.insert(entry.id)
                    }
                }
                if batch.count < batchSize { break }
                offset += batch.count
            }

            if canCache, let cacheKey {
                titleCandidateCache.removeAll()
                titleCandidateCache[cacheKey] = cacheableEntries
            }
        }
        return ids
    }

    private func refineResults(_ results: [MediaItem], network: [String], language: [String], genre: [String], year: [String], state: [MediaState], badge: String?, provider: [String] = [], searchText: String, category: NavigationCategory? = nil, smartRules: [SmartRule] = [], smartMatchAny: Bool = false, appliesCategoryFilter: Bool = false, libraryVersion: Int? = nil, payloadVersion: Int? = nil) throws -> [MediaItem] {
        try Task.checkCancellation()
        let normalizedNets = Set(network.map { $0.lowercased() })
        let normalizedLanguages = Set(language.map { $0.lowercased() })
        let normalizedGenres = Set(genre.map { $0.lowercased() })
        let normalizedProviders = Set(provider.map { $0.lowercased() })
        let normalizedYears = Set(year)
        let selectedStates = Set(state)
        let searchTokens = searchText.isEmpty ? nil : searchText.split(separator: " ").map(String.init)
        let now = Date()
        let radarBadges: Set<String> = ["NEW", "BINGE DROP", "PREMIERE", "FINALE"]
        let calendar = Calendar.current

        func passesNonSearchFilters(_ item: MediaItem) -> Bool {
            if appliesCategoryFilter && !matchesIndexedFacetCategory(item, category: category) {
                return false
            }

            if !smartRules.isEmpty {
                guard applySmartRule(item, rules: smartRules, matchAny: smartMatchAny) else { return false }
            }

            if category == .quickBites {
                guard item.stateValue != "Dropped" && item.stateValue != "On Hold" else { return false }
                guard item.tasteValue != "Dislike" else { return false }
                if item.typeValue == "Movie" {
                    let runtime = item.cachedRuntime ?? 0
                    guard runtime > 0 && runtime < 90 else { return false }
                } else if item.typeValue == "TV Show" {
                    let epRuntime = item.cachedEpisodeRuntime ?? 0
                    guard epRuntime > 0 && epRuntime <= 35 else { return false }
                } else {
                    return false
                }
            }

            if category == .releaseRadar {
                guard let b = item.storedSmartBadgeLabel, radarBadges.contains(b) else { return false }
                let airDate = item.cachedNextAiringDate ?? item.releaseDate ?? .distantFuture
                guard airDate <= now else { return false }
            }

            if category == .onThisWeek {
                guard let releaseDate = item.releaseDate, DateUtils.sameWeek(releaseDate, now, calendar: calendar) else { return false }
            }

            if let b = badge {
                guard item.storedSmartBadgeLabel == b else { return false }
            }

            if !normalizedNets.isEmpty {
                guard let rawNets = item.cachedNetwork else { return false }
                let itemNets = rawNets.commaSeparatedValues
                guard itemNets.contains(where: { normalizedNets.contains($0.lowercased()) }) else { return false }
            }

            if !normalizedLanguages.isEmpty {
                guard let itemLanguage = item.cachedLanguage,
                      normalizedLanguages.contains(itemLanguage.lowercased()) else { return false }
            }

            if !normalizedGenres.isEmpty {
                let itemGenres = Set(item.cachedGenres.map { $0.lowercased() })
                guard !itemGenres.isDisjoint(with: normalizedGenres) else { return false }
            }

            if !normalizedProviders.isEmpty {
                let itemProviders = Set(item.cachedWatchProviders.map { $0.lowercased() })
                guard !itemProviders.isDisjoint(with: normalizedProviders) else { return false }
            }

            if !normalizedYears.isEmpty {
                guard let date = item.releaseDate else { return false }
                let itemYear = String(calendar.component(.year, from: date))
                guard normalizedYears.contains(itemYear) else { return false }
            }

            if !selectedStates.isEmpty {
                guard let itemState = item.state,
                      selectedStates.contains(itemState) else { return false }
            }

            return true
        }

        // Step 1: Apply non-search filters
        let nonSearchFiltered = results.filter { passesNonSearchFilters($0) }

        // Step 2: Apply search filter with scoring
        guard let tokens = searchTokens, !tokens.isEmpty else {
            return nonSearchFiltered
        }

        let scorer = SearchScorer(tokens: tokens)

        // Signposted for Instruments profiling (2C): measure payload construction
        // vs scoring before adding any caching layer over searchPayload.
        let signposter = Self.searchSignposter
        let payloadState = signposter.beginInterval("searchPayloadBuild")
        // Precompute the lowercased search payload once per item and reuse it for
        // both the AND and OR passes (avoids re-lowercasing every field per token).
        // Keyed by payloadVersion (full-refresh token) so single-item ticks don't wipe it.
        let payloads: [(MediaItem, SearchPayload)] = nonSearchFiltered.map {
            ($0, cachedSearchPayload(for: $0, version: payloadVersion ?? libraryVersion))
        }
        signposter.endInterval("searchPayloadBuild", payloadState)

        let scoringState = signposter.beginInterval("searchScoring")
        // Score each payload once, then apply the AND filter and — only if it
        // yields nothing — the OR fallback to the same evaluations. The fallback
        // used to re-run the full scorer over every candidate, doubling the cost
        // of the (common) multi-token query that never matches all tokens.
        let evaluations: [(MediaItem, SearchEvaluation)] = payloads.map { (item, payload) in
            (item, scorer.evaluate(payload: payload))
        }
        var scored = evaluations.compactMap { (item, evaluation) -> (MediaItem, Int)? in
            guard evaluation.isEligibleForAllTokens else { return nil }
            return (item, evaluation.score)
        }

        if scored.isEmpty, tokens.count > 1 {
            scored = evaluations.compactMap { (item, evaluation) -> (MediaItem, Int)? in
                guard evaluation.isEligibleForAnyToken else { return nil }
                return (item, evaluation.score)
            }
        }
        signposter.endInterval("searchScoring", scoringState)

        // Sort by score descending with stable tiebreak on item ID
        scored.sort {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.id < $1.0.id
        }
        return scored.map(\.0)
    }

    private func indexedFacetItemIDs(
        network: [String],
        genre: [String],
        provider: [String]
    ) -> Set<String>? {
        var filters: [(kind: MediaFacetKind, keys: [String])] = []

        if !network.isEmpty {
            filters.append((.network, normalizedFacetKeys(network)))
        }
        if !genre.isEmpty {
            filters.append((.genre, normalizedFacetKeys(genre)))
        }
        if !provider.isEmpty {
            filters.append((.provider, normalizedFacetKeys(provider)))
        }
        guard !filters.isEmpty else { return nil }

        var matchingIDs: Set<String>?
        for filter in filters {
            guard !filter.keys.isEmpty else { return [] }
            let kind = filter.kind.rawValue
            let keys = filter.keys
            let countDescriptor = FetchDescriptor<MediaFacetIndex>(
                predicate: #Predicate { $0.kind == kind && keys.contains($0.key) }
            )
            if let count = try? modelContext.fetchCount(countDescriptor),
               count > LibraryScanLimits.indexedFacetCandidateLimit {
                return nil
            }
            var descriptor = FetchDescriptor<MediaFacetIndex>(
                predicate: #Predicate { $0.kind == kind && keys.contains($0.key) }
            )
            descriptor.propertiesToFetch = [\.mediaItemID]
            guard let entries = try? modelContext.fetch(descriptor) else {
                // Some lightweight test containers intentionally omit the index model.
                // Fall back to the established in-memory filtering path in that case.
                return nil
            }

            if entries.isEmpty {
                let indexCount = (try? modelContext.fetchCount(FetchDescriptor<MediaFacetIndex>())) ?? 0
                // An empty index means its one-time backfill has not completed yet.
                // Preserve correct results by using the established filtering path.
                guard indexCount > 0 else { return nil }
            }

            let ids = Set(entries.map(\.mediaItemID))
            matchingIDs = matchingIDs.map { $0.intersection(ids) } ?? ids
        }

        return matchingIDs
    }

    private func normalizedFacetKeys(_ values: [String]) -> [String] {
        Array(
            Set(values.compactMap { value in
                let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return key.isEmpty ? nil : key
            })
        )
    }

    private func matchesIndexedFacetCategory(
        _ item: MediaItem,
        category: NavigationCategory?
    ) -> Bool {
        guard item.isSoftDeleted == false else { return false }

        switch category {
        case .movie:
            return item.typeValue == MediaType.movie.rawValue
        case .tvShow:
            return item.typeValue == MediaType.tvShow.rawValue
        case .all:
            return true
        default:
            return false
        }
    }

    private func applySmartRule(_ item: MediaItem, rules: [SmartRule], matchAny: Bool = false) -> Bool {
        let satisfies: (SmartRule) -> Bool = { rule in
            switch rule {
            case .genre(let genres):
                return genres.contains { g in item.cachedGenres.contains(g) }
            case .releaseYear(let year, let comp):
                guard let releaseDate = item.releaseDate else { return false }
                let itemYear = Calendar.current.component(.year, from: releaseDate)
                switch comp {
                case .equals: return itemYear == year
                case .after: return itemYear > year
                case .before: return itemYear < year
                }
            case .releaseYearRange(let start, let end):
                guard let releaseDate = item.releaseDate else { return false }
                let itemYear = Calendar.current.component(.year, from: releaseDate)
                return itemYear >= start && itemYear <= end
            case .mediaType(let types):
                guard let type = item.type else { return false }
                return types.contains(type)
            case .state(let states):
                guard let state = item.state else { return false }
                return states.contains(state)
            case .taste(let tastes):
                guard let taste = item.taste else { return false }
                return tastes.contains(taste)
            case .badge(let badges):
                guard let itemBadge = item.storedSmartBadgeLabel else { return false }
                return badges.contains(itemBadge)
            case .network(let networks):
                guard let rawNets = item.cachedNetwork else { return false }
                let itemNetworks = rawNets.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                return networks.contains { n in itemNetworks.contains(n.lowercased()) }
            case .language(let languages):
                guard let itemLang = item.cachedLanguage?.lowercased() else { return false }
                return languages.contains { $0.lowercased() == itemLang }
            }
        }
        // Empty rule sets match everything (legacy semantics) in both modes.
        if rules.isEmpty { return true }
        return matchAny ? rules.contains(where: satisfies) : rules.allSatisfy(satisfies)
    }

    private func applySmartRules(_ items: [MediaItem], rules: [SmartRule], matchAny: Bool = false) -> [MediaItem] {
        items.filter { applySmartRule($0, rules: rules, matchAny: matchAny) }
    }

    private func fetchRecentlyAdded(category: NavigationCategory) -> [MediaThumbnailMetadata] {
        if category == .home { return [] }
        var recentDesc = FetchDescriptor<MediaItem>()
        recentDesc.propertiesToFetch = MediaItem.thumbnailProperties
        recentDesc.sortBy = [
            SortDescriptor<MediaItem>(\.dateAdded, order: .reverse),
            SortDescriptor<MediaItem>(\.title, order: .forward)
        ]
        recentDesc.fetchLimit = 12
        
        // Apply category-specific filter so Recently Added respects the current view scope
        if let categoryPredicate = categoryFilterPredicate(category: category) {
            recentDesc.predicate = categoryPredicate
        }
        
        if let recentItems = try? modelContext.fetch(recentDesc) {
            return recentItems.map { toMetadata($0) }
        }
        return []
    }
    
    private func categoryFilterPredicate(category: NavigationCategory) -> Predicate<MediaItem>? {
        switch category {
        case .movie:
            return #Predicate { $0.typeValue == "Movie" }
        case .tvShow:
            return #Predicate { $0.typeValue == "TV Show" }
        case .completed:
            return #Predicate { $0.stateValue == "Completed" }
        case .inProgress:
            return #Predicate { $0.stateValue == "Active" && $0.storedIsUpcoming == false }
        case .watchlist:
            return #Predicate { $0.stateValue == "Wishlist" && $0.storedIsUpcoming == false }
        case .loved:
            return #Predicate { $0.tasteValue == "Love" }
        case .disliked:
            return #Predicate { $0.tasteValue == "Dislike" }
        case .archive:
            return #Predicate { $0.stateValue == "On Hold" || $0.stateValue == "Dropped" }
        default:
            return nil
        }
    }

    /// All library TMDB IDs. Pass `version` (a MediaStateService change counter)
    /// to reuse a cached snapshot across calls with an unchanged library; pass
    /// nil to always refetch.
    func allLibraryTMDBIDs(version: Int? = nil) throws -> Set<String> {
        if let version, let cache = libraryIDCache, cache.version == version {
            return cache.ids
        }
        var descriptor = FetchDescriptor<MediaItem>()
        descriptor.propertiesToFetch = [\.id]
        let items = try modelContext.fetch(descriptor)
        let ids = Set(items.map { $0.id })
        if let version {
            libraryIDCache = (version, ids)
        }
        return ids
    }

    struct LibraryMetadata: Sendable {
        let networks: [DiscoveryNode]
        let studios: [DiscoveryNode]
        let genres: [DiscoveryNode]
        let languages: [DiscoveryNode]
        let providers: [DiscoveryNode]
    }

    func fetchLibraryMetadata() throws -> LibraryMetadata {
        let netDescriptor = FetchDescriptor<NetworkEntity>(sortBy: [
            SortDescriptor(\.count, order: .reverse),
            SortDescriptor(\.name, order: .forward)
        ])
        let genreDescriptor = FetchDescriptor<GenreEntity>(sortBy: [
            SortDescriptor(\.count, order: .reverse),
            SortDescriptor(\.name, order: .forward)
        ])
        let langDescriptor = FetchDescriptor<LanguageEntity>(sortBy: [
            SortDescriptor(\.count, order: .reverse),
            SortDescriptor(\.code, order: .forward)
        ])

        let nets = (try? modelContext.fetch(netDescriptor)) ?? []
        let hiddenSet = MediaFilterPredicates.hiddenStudiosSet()
        let filteredNets = nets.filter { !hiddenSet.contains($0.name.lowercased()) && $0.count >= 4 }

        let snNetworks = filteredNets
            .filter { $0.kind == "network" || $0.kind.isEmpty }
            .map { DiscoveryNode(name: $0.name, logoPath: $0.logoPath, count: $0.count, themeColorHex: $0.themeColorHex, sourceNames: $0.sourceNames) }
        let snStudios = filteredNets
            .filter { $0.kind == "studio" }
            .map { DiscoveryNode(name: $0.name, logoPath: $0.logoPath, count: $0.count, themeColorHex: $0.themeColorHex, sourceNames: $0.sourceNames) }

        let providerDescriptor = FetchDescriptor<ProviderEntity>(sortBy: [
            SortDescriptor(\.count, order: .reverse),
            SortDescriptor(\.name, order: .forward)
        ])
        let providerEntities = (try? modelContext.fetch(providerDescriptor)) ?? []

        let genres = (try? modelContext.fetch(genreDescriptor)) ?? []
        let langs = (try? modelContext.fetch(langDescriptor)) ?? []

        return LibraryMetadata(
            networks: snNetworks,
            studios: snStudios,
            genres: genres.map { DiscoveryNode(name: $0.name, logoPath: nil, count: $0.count) },
            languages: langs.map { DiscoveryNode(name: LanguageUtils.languageName(for: $0.code), code: $0.code, logoPath: nil, count: $0.count) },
            providers: providerEntities.filter { $0.count >= 1 }.map { DiscoveryNode(name: $0.name, logoPath: $0.logoPath, count: $0.count) }
        )
    }

    func fetchDistinctYears() async -> [String] {
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.releaseDate != nil },
            sortBy: [SortDescriptor(\.releaseDate, order: .reverse)]
        )
        descriptor.propertiesToFetch = [\.releaseDate]
        descriptor.fetchLimit = LibraryScanLimits.metadataScanCap
        let items = (try? modelContext.fetch(descriptor)) ?? []
        let years = Set(items.compactMap { $0.releaseDate.flatMap { Calendar.current.component(.year, from: $0) } })
        return years.sorted(by: >).map(String.init)
    }

    func fetchMetadataIfMatches(
        for id: PersistentIdentifier,
        category: NavigationCategory,
        searchText: String,
        network: [String] = [],
        language: [String] = [],
        genre: [String] = [],
        year: [String] = [],
        state: [MediaState] = [],
        badge: String? = nil,
        provider: [String] = [],
        collectionID: UUID? = nil
    ) throws -> MediaThumbnailMetadata? {
        guard let fetchedItem = modelContext.model(for: id) as? MediaItem else { return nil }
        
        if let collectionID = collectionID {
            let collectionDescriptor = FetchDescriptor<MediaCollection>(predicate: #Predicate { $0.id == collectionID })
            if let collection = try? modelContext.fetch(collectionDescriptor).first {
                if collection.isSmart {
                    if !applySmartRules([fetchedItem], rules: collection.smartRules, matchAny: collection.smartMatchAny).contains(where: { $0.id == fetchedItem.id }) {
                        return nil
                    }
                } else if !collection.items.contains(where: { $0.id == fetchedItem.id }) {
                    return nil
                }
            }
        }
        
        guard MediaCategoryMatcher.matches(fetchedItem, category: category) else { return nil }
        
        let refined = try refineResults(
            [fetchedItem],
            network: network,
            language: language,
            genre: genre,
            year: year,
            state: state,
            badge: badge,
            provider: provider,
            searchText: searchText,
            category: category
        )
        
        guard let matchingItem = refined.first else { return nil }
        return toMetadata(matchingItem)
    }

    func toMetadata(_ item: MediaItem) -> MediaThumbnailMetadata {
        MediaThumbnailMetadata(item: item)
    }

    /// Live match-count preview for unsaved rule sets in the collection editor.
    /// Same evaluation path as countItems' smart branch, minus the saved collection.
    func countPreview(matching ruleSet: SmartRuleSet) throws -> Int {
        let basePredicate = MediaFilterPredicates.buildFilteredPredicate(
            category: .all, searchToken: "", stateValue: nil, badge: nil, language: nil
        )
        var desc = FetchDescriptor<MediaItem>(predicate: basePredicate)
        desc.propertiesToFetch = [\.id]
        desc.fetchLimit = LibraryScanLimits.smartCollectionCountCap
        let items = try modelContext.fetch(desc)
        return try refineResults(
            items, network: [], language: [], genre: [], year: [], state: [],
            badge: nil, provider: [], searchText: "",
            smartRules: ruleSet.rules, smartMatchAny: ruleSet.matchAny
        ).count
    }

    func countItems(category: NavigationCategory, collectionID: UUID? = nil) async throws -> Int {
        let basePredicate = MediaFilterPredicates.buildFilteredPredicate(
            category: category, searchToken: "", stateValue: nil, badge: nil, language: nil
        )
        if let cid = collectionID {
            let colDescriptor = FetchDescriptor<MediaCollection>(predicate: #Predicate { $0.id == cid })
            if let collection = try? modelContext.fetch(colDescriptor).first {
                if collection.isSmart && !collection.smartRules.isEmpty {
                    // Smart rules require Swift-level evaluation — fetch lean rule properties and count
                    var desc = FetchDescriptor<MediaItem>(predicate: basePredicate)
                    desc.propertiesToFetch = MediaItem.smartRuleProperties
                    desc.fetchLimit = LibraryScanLimits.smartCollectionCountCap
                    let items = try modelContext.fetch(desc)
                    let refined = try refineResults(items, network: [], language: [], genre: [], year: [], state: [], badge: nil, provider: [], searchText: "", smartRules: collection.smartRules, smartMatchAny: collection.smartMatchAny)
                    return refined.count
                }
                let itemIDs = collection.items.compactMap { $0.id }
                if itemIDs.isEmpty { return 0 }
                let pred = MediaFilterPredicates.buildManualCollectionPredicate(itemIDs: itemIDs, stateValue: nil)
                return try modelContext.fetchCount(FetchDescriptor<MediaItem>(predicate: pred))
            }
            return 0
        }
        if category == .onThisWeek || category == .releaseRadar || category == .quickBites {
            var desc = FetchDescriptor<MediaItem>(predicate: basePredicate)
            desc.propertiesToFetch = MediaItem.thumbnailProperties
            desc.fetchLimit = LibraryScanLimits.metadataScanCap
            let items = (try? modelContext.fetch(desc)) ?? []
            let refined = (try? refineResults(
                items,
                network: [],
                language: [],
                genre: [],
                year: [],
                state: [],
                badge: nil,
                provider: [],
                searchText: "",
                // Must be passed: refineResults defaults `category` to nil, which skipped the
                // category-specific date filters (the `sameWeek` check for .onThisWeek), so the
                // hub card's count was "items with any release date" while the list was correct.
                category: category,
                smartRules: [],
                smartMatchAny: false
            )) ?? []
            return refined.count
        }
        return try modelContext.fetchCount(FetchDescriptor<MediaItem>(predicate: basePredicate))
    }

}

private struct CachedFilterActor {
    let containerID: ObjectIdentifier
    let actor: MediaFilterActor
}

private let _filterActorCache = OSAllocatedUnfairLock<CachedFilterActor?>(uncheckedState: nil)

extension MediaFilterActor {
    static func shared(modelContainer: ModelContainer) -> MediaFilterActor {
        let containerID = ObjectIdentifier(modelContainer)
        return _filterActorCache.withLockUnchecked { state in
            if let cached = state, cached.containerID == containerID {
                return cached.actor
            }
            let actor = MediaFilterActor(modelContainer: modelContainer)
            state = CachedFilterActor(containerID: containerID, actor: actor)
            return actor
        }
    }
}
