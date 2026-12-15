import XCTest
import SwiftData
@testable import MediaTracker

@MainActor
final class SearchViewModelTests: MTTestCase {
    private var viewModel: SearchViewModel!

    override func setUp() async throws {
        try await super.setUp()
        await MainActor.run {
            let schema = Schema([MediaItem.self, MovieDetails.self, TVShowDetails.self, TVSeason.self, SeasonCastMember.self, TVEpisode.self, CastMember.self, MediaCollection.self])
            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            let container = try! ModelContainer(for: schema, configurations: [config])
            viewModel = SearchViewModel(modelContainer: container)
        }
    }

    override func tearDown() async throws {
        // Cancels the debounce task so performSearch never fires between tests.
        await MainActor.run {
            viewModel.cancelAllSearchOperations()
            viewModel = nil
        }
        try await super.tearDown()
    }

    func testIsSearchingNotSetImmediatelyDuringDebounceWindow() {
        XCTAssertFalse(viewModel.isSearching)
        viewModel.handleSearchTextChange("batman", selectedType: .movie)
        // Must stay false synchronously to prevent flickering skeletons on raw keystrokes
        XCTAssertFalse(viewModel.isSearching)
    }

    func testIsSearchingResetOnEmptyText() {
        viewModel.handleSearchTextChange("batman", selectedType: .movie)
        viewModel.handleSearchTextChange("", selectedType: .movie)
        XCTAssertFalse(viewModel.isSearching)
        XCTAssertTrue(viewModel.movieResults.isEmpty)
        XCTAssertTrue(viewModel.tvResults.isEmpty)
        XCTAssertTrue(viewModel.filteredLocalResults.isEmpty)
    }
}
