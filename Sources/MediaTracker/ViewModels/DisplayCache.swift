import Foundation
import SwiftUI
import SwiftData

@Observable @MainActor
class DisplayCache {
    var displayedItems: [MediaThumbnailMetadata] = []
    var recentlyAddedItems: [MediaThumbnailMetadata] = []
    var homeContinueWatchingItems: [MediaThumbnailMetadata] = []
    /// True once Home has produced a result, even if both rails are legitimately
    /// empty. Without this, an empty-but-loaded Home looks like a first load on
    /// every refresh and is repeatedly replaced by a skeleton.
    var homeLoaded = false
    var groupedItems: [(String, [MediaThumbnailMetadata])] = []
    var recommendations: [MediaThumbnailMetadata] = []
    /// True once a recommendations fetch has settled (even empty), so the
    /// For You row can tell loading skeletons apart from a real empty state.
    var recommendationsFetched = false
    var pickOfTheDay: [MediaThumbnailMetadata] = []
    var pickOfTheDayDate: Date? = nil
    var featuredUpcomingItems: [MediaThumbnailMetadata] = []
    var libraryTMDBIDs: Set<String> = []
    var calendarCache: [Date: CalendarResult] = [:]
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?

    func purgeAll() {
        displayedItems = []
        recentlyAddedItems = []
        homeContinueWatchingItems = []
        homeLoaded = false
        groupedItems = []
        recommendations = []
        recommendationsFetched = false
        pickOfTheDay = []
        pickOfTheDayDate = nil
        featuredUpcomingItems = []
        libraryTMDBIDs = []
        calendarCache = [:]
    }

    @discardableResult
    func trimDisplayedPrefix(keeping limit: Int) -> Int {
        guard displayedItems.count > limit else { return 0 }
        let removed = displayedItems.count - max(0, limit)
        displayedItems.removeFirst(removed)
        return removed
    }

    /// Applies a full filter result atomically — all property mutations within this
    /// single call are coalesced into one SwiftUI observation notification.
    func applyFilterResult(_ result: PaginatedResult) {
        displayedItems = result.displayed
        featuredUpcomingItems = result.featuredUpcoming
        recentlyAddedItems = result.recentlyAdded
        homeContinueWatchingItems = result.homeContinueWatching
        groupedItems = result.grouped
        pickOfTheDay = result.pickOfTheDay
        if !result.recommendations.isEmpty {
            recommendations = result.recommendations
        }
        
        // Prewarm after the visible content settles: decoding dozens of posters
        // in the same turn as the content swap steals CPU from the cells that
        // are painting right now.
        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            let session = ImageCache.shared.beginPrewarmSession()
            prewarmCarouselImages(session: session)
        }
    }

    private func prewarmCarouselImages(session: PrewarmSessionToken) {
        let cache = ImageCache.shared

        cache.prewarmImages(displayedItems, limit: 18, targetSize: .thumbSmall, priority: .normal, session: session)
        cache.prewarmImages(recentlyAddedItems, limit: 8, targetSize: .thumbSmall, priority: .low, session: session)

        // Continue Watching uses the same portrait artwork as Coming Soon and
        // Recently Added, so share their small-poster cache entries.
        cache.prewarmImages(homeContinueWatchingItems, targetSize: .thumbSmall, priority: .normal, session: session)

        cache.prewarmImages(featuredUpcomingItems, limit: 8, targetSize: .thumbSmall, priority: .normal, session: session)

        // Pick of the Day & For You
        if !pickOfTheDay.isEmpty {
            cache.prewarmImages(pickOfTheDay, limit: 4, targetSize: .thumbSmall, priority: .low, session: session)
            let podBackdrops = pickOfTheDay.prefix(4).compactMap(\.cardBackdropURL).compactMap(URL.init(string:))
            cache.prewarmImages(urls: podBackdrops, targetSize: .backdropCompact, priority: .low, session: session)
        }
        if !recommendations.isEmpty {
            cache.prewarmImages(recommendations, limit: 6, targetSize: .thumbSmall, priority: .low, session: session)
            let recBackdrops = recommendations.prefix(6).compactMap(\.cardBackdropURL).compactMap(URL.init(string:))
            cache.prewarmImages(urls: recBackdrops, targetSize: .backdropCompact, priority: .low, session: session)
            let recLogos = recommendations.prefix(6).compactMap(\.logoURL).compactMap(URL.init(string:))
            cache.prewarmImages(urls: recLogos, targetSize: .cardLogo, priority: .low, session: session)
        }
    }

    /// Keeps a bounded calendar window around the currently displayed month.
    /// Adjacent-month preloading remains instant while repeated navigation cannot
    /// retain an unbounded number of historical or future months.
    func trimCalendarCache(around month: Date, keepMonthsEachDirection: Int = 6) {
        let calendar = Calendar.current
        let normalizedMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: month)) ?? month
        let lowerBound = calendar.date(byAdding: .month, value: -keepMonthsEachDirection, to: normalizedMonth) ?? normalizedMonth
        let upperBound = calendar.date(byAdding: .month, value: keepMonthsEachDirection, to: normalizedMonth) ?? normalizedMonth
        calendarCache = calendarCache.filter { $0.key >= lowerBound && $0.key <= upperBound }
    }

    /// Applies a single-item update to every list this cache owns that may reference
    /// the item, with the option to animate. Centralizes the list-walking logic that
    /// used to be open-coded in `ContentView.updateSingleItemInContentView` and
    /// `FilteredLibraryGridView.updateSingleItem`. If `updated` is nil the item is
    /// removed from all lists.
    func applyUpdate(_ updated: MediaThumbnailMetadata?, id: PersistentIdentifier, animated: Bool = true) {
        let mutate = {
            self.replaceInList(&self.displayedItems, id: id, updated: updated)
            self.replaceInList(&self.recentlyAddedItems, id: id, updated: updated)
            self.replaceInList(&self.homeContinueWatchingItems, id: id, updated: updated)
            self.replaceInList(&self.featuredUpcomingItems, id: id, updated: updated)
            self.replaceInList(&self.recommendations, id: id, updated: updated)
            self.replaceInList(&self.pickOfTheDay, id: id, updated: updated)

            for i in 0..<self.groupedItems.count {
                self.replaceInList(&self.groupedItems[i].1, id: id, updated: updated)
            }
        }

        // No withAnimation: single-item metadata swaps don't need a full-list
        // relayout spring — SwiftUI's diff already crossfades the changed cell.
        // Animating every list mutation re-ran the ForEach with implicit anims.
        mutate()
    }

    private func replaceInList(_ list: inout [MediaThumbnailMetadata], id: PersistentIdentifier, updated: MediaThumbnailMetadata?) {
        if let index = list.firstIndex(where: { $0.id == id }) {
            if let updated {
                list[index] = updated
            } else {
                list.remove(at: index)
            }
        }
    }
}
