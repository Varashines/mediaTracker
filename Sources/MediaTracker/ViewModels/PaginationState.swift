import Foundation

@Observable @MainActor
class PaginationState {
    var totalItemCount: Int = 0
    let pageSize: Int = 50
    var isLoadingMore: Bool = false
    /// True while the initial fetch for the current category is in flight —
    /// gates the main grid so it shows a skeleton instead of flashing the
    /// empty state on first load / category switches.
    var isInitialLoad: Bool = false
    /// The first fetch failed and there is no snapshot to show. Home uses this to
    /// distinguish a real empty library from a failed load.
    var initialLoadFailed: Bool = false
    var isLoadingPrevious: Bool = false
    /// Number of older pages released from memory while scrolling forward.
    var droppedItemCount: Int = 0
    let maxRetainedItems = 250

    func resetWindow() {
        isLoadingPrevious = false
        droppedItemCount = 0
    }

    func forwardOffset(displayedCount: Int, upcomingHoisted: Int = 0) -> Int {
        displayedCount + droppedItemCount + upcomingHoisted
    }

    func previousPageRequest() -> (offset: Int, limit: Int) {
        let offset = max(0, droppedItemCount - pageSize)
        let limit = min(pageSize, droppedItemCount)
        return (offset, limit)
    }
}
