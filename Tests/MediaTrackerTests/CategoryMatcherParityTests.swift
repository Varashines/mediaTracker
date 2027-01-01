import XCTest
import SwiftData
@testable import MediaTracker

/// Parity tests between `MediaCategoryMatcher` (in-memory semantics) and
/// `MediaFilterPredicates.buildFilteredPredicate` (database semantics),
/// plus smart-rule parity between `countItems` and `filterAndSort`.
final class CategoryMatcherParityTests: MTTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var actor: MediaFilterActor!

    override func setUpWithError() throws {
        let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [config])
        context = ModelContext(container)
        actor = MediaFilterActor(modelContainer: container)
    }

    @MainActor
    private func insert(_ id: String, configure: (MediaItem) -> Void) {
        let item = MediaItem(id: id, title: id, overview: "", type: .tvShow)
        configure(item)
        context.insert(item)
        // syncCachedProperties recomputes storedIsUpcoming from air dates —
        // capture the intended flag and restore it after syncing.
        let intendedUpcoming = item.storedIsUpcoming
        item.syncCachedProperties()
        item.storedIsUpcoming = intendedUpcoming
    }

    @MainActor
    func testInProgressExcludesUpcomingActiveItems() async throws {
        insert("active") { $0.stateValue = "Active"; $0.storedIsUpcoming = false }
        insert("upcomingActive") { $0.stateValue = "Active"; $0.storedIsUpcoming = true }
        try context.save()

        let result = try await actor.filterAndSort(category: .inProgress, searchText: "", sortOrder: .alphabetical, network: [], language: [])
        XCTAssertEqual(Set(result.displayed.map(\.itemID)), ["active"], "Upcoming active items must not appear in .inProgress")

        let viaPredicate = try context.fetch(FetchDescriptor<MediaItem>(predicate: MediaFilterPredicates.buildFilteredPredicate(category: .inProgress, searchToken: "", stateValue: nil, badge: nil, language: nil)))
        XCTAssertEqual(Set(viaPredicate.map(\.id)), ["active"], "Predicate path must agree with matcher")
    }

    @MainActor
    func testMatcherMatchesPredicateForStateCategories() throws {
        insert("wishlist") { $0.stateValue = "Wishlist"; $0.storedIsUpcoming = false }
        insert("wishlistUpcoming") { $0.stateValue = "Wishlist"; $0.storedIsUpcoming = true }
        insert("completed") { $0.stateValue = "Completed" }
        insert("onHold") { $0.stateValue = "On Hold" }
        insert("dropped") { $0.stateValue = "Dropped" }
        insert("loved") { $0.stateValue = "Active"; $0.tasteValue = "Love" }
        insert("disliked") { $0.stateValue = "Active"; $0.tasteValue = "Dislike" }
        insert("movie") { $0.typeValue = "Movie" }
        insert("deleted") { $0.stateValue = "Active"; $0.isSoftDeleted = true }
        try context.save()

        let all = try context.fetch(FetchDescriptor<MediaItem>())
        for category in [NavigationCategory.watchlist, .completed, .archive, .loved, .disliked, .movie, .tvShow, .all] {
            let matcherIDs = Set(all.filter { MediaCategoryMatcher.matches($0, category: category) }.map { $0.id })
            let predicateIDs = Set(try context.fetch(FetchDescriptor<MediaItem>(predicate: MediaFilterPredicates.buildFilteredPredicate(category: category, searchToken: "", stateValue: nil, badge: nil, language: nil))).map { $0.id })
            XCTAssertEqual(matcherIDs, predicateIDs, "Matcher/predicate drift for \(category.rawValue)")
        }

        // Soft-deleted items never match any category through the matcher
        XCTAssertTrue(all.filter { $0.isSoftDeleted }.allSatisfy { !MediaCategoryMatcher.matches($0, category: .all) })
    }

    @MainActor
    func testSmartRuleParityBetweenCountAndFilter() async throws {
        // Fixed dates: the rule below is `before 2017`, so a relative "10 years ago"
        // silently started matching nothing once the clock passed 2027.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let oldDate = calendar.date(from: DateComponents(year: 2016, month: 6, day: 1))!
        let newDate = calendar.date(from: DateComponents(year: 2020, month: 6, day: 1))!
        insert("oldMovie") { $0.typeValue = "Movie"; $0.releaseDate = oldDate }
        insert("newMovie") { $0.typeValue = "Movie"; $0.releaseDate = newDate }
        insert("oldShow") { $0.typeValue = "TV Show"; $0.releaseDate = oldDate }
        try context.save()

        try await assertSmartRuleParity(matchAny: false)
        try await assertSmartRuleParity(matchAny: true)
    }

    @MainActor
    private func assertSmartRuleParity(matchAny: Bool) async throws {
        let collection = MediaCollection(name: "Parity \(matchAny)", systemImage: "clock", isSmart: true)
        // "10 years ago" resolves to calendar year 2016 — before(2017) matches the old items.
        collection.smartRuleSet = SmartRuleSet(matchAny: matchAny, rules: [.releaseYear(2017, .before), .mediaType(.tvShow)])
        context.insert(collection)
        try context.save()

        let count = try await actor.countItems(category: .all, collectionID: collection.id)
        let result = try await actor.filterAndSort(category: .all, searchText: "", sortOrder: .alphabetical, network: [], language: [], collectionID: collection.id)
        XCTAssertEqual(count, result.totalCount, "Smart-rule evaluation must be identical for counting and display (matchAny=\(matchAny))")

        if matchAny {
            // old (<2017) OR TV show → oldMovie + oldShow
            XCTAssertEqual(count, 2)
            XCTAssertEqual(Set(result.displayed.map(\.itemID)), ["oldMovie", "oldShow"])
        } else {
            // old AND TV show → only oldShow
            XCTAssertEqual(count, 1)
            XCTAssertEqual(result.displayed.first?.itemID, "oldShow")
        }

        // Single-item incremental path must agree too
        for item in try context.fetch(FetchDescriptor<MediaItem>()) {
            let metadata = try await actor.fetchMetadataIfMatches(for: item.persistentModelID, category: .all, searchText: "", collectionID: collection.id)
            XCTAssertEqual(metadata != nil, result.displayed.contains(where: { $0.itemID == item.id }), "Incremental match drift for \(item.id) (matchAny=\(matchAny))")
        }
    }
}
