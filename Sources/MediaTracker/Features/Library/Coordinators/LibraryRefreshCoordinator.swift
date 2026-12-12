import Foundation
import SwiftData
import SwiftUI

/// Owns library refresh/load-more task lifetimes and snapshots, keeping
/// `LibraryDetailView` focused on presentation and navigation.
@MainActor
final class LibraryRefreshCoordinator {
    let viewModel: MediaViewModel
    let modelContainer: ModelContainer

    private var updateTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var loadPreviousTask: Task<Void, Never>?

    init(viewModel: MediaViewModel, modelContainer: ModelContainer) {
        self.viewModel = viewModel
        self.modelContainer = modelContainer
    }

    private var filterActor: MediaFilterActor {
        MediaFilterActor.shared(modelContainer: modelContainer)
    }

    func performUpdate() {
        guard !SleepManager.shared.isAsleep else { return }

        let snapshot = FilterSnapshot(from: viewModel)
        // Cancel before the category guard. Otherwise leaving Home/All for
        // Insights/Discover/Upcoming lets the old whole-library filter keep
        // running and contend with the destination screen.
        updateTask?.cancel()
        if snapshot.category == .discover || snapshot.category == .insights || snapshot.category == .upcoming || snapshot.category == .onThisWeek || (snapshot.category == .smartHub && snapshot.collectionID == nil) { return }

        // Set the loading state before the task starts. Leaving it to the task body
        // let Home render its empty-state CTA for a frame on every cold load.
        let isSoftUpdate: Bool
        if snapshot.category == .home {
            // A loaded Home with legitimately empty rails is still a loaded Home;
            // do not replace it with a skeleton on every refresh.
            isSoftUpdate = viewModel.display.homeLoaded
                || !viewModel.display.homeContinueWatchingItems.isEmpty
                || !viewModel.display.groupedItems.isEmpty
        } else {
            isSoftUpdate = !viewModel.display.displayedItems.isEmpty
        }
        if !isSoftUpdate {
            viewModel.display.displayedItems = []
            viewModel.pagination.isLoadingMore = false
            viewModel.pagination.resetWindow()
            viewModel.pagination.isInitialLoad = true
            viewModel.pagination.initialLoadFailed = false
        }

        updateTask?.cancel()
        // Background refresh while the user is deep in a trimmed window: re-fetch
        // the same offset window instead of replacing it with page 1 (which would
        // jump the scroll). Explicit filter changes still reset pagination.
        let preservesWindow = isSoftUpdate
            && snapshot.category != .home
            && snapshot.groupBy == .none
            && viewModel.pagination.droppedItemCount > 0
        updateTask = Task { [weak self] in
            guard let self else { return }

            do {
                let libraryVersion = MediaStateService.shared.libraryChangeToken
                let payloadVersion = MediaStateService.shared.fullRefreshToken
                var offset = preservesWindow ? viewModel.pagination.droppedItemCount : 0
                var limit = preservesWindow ? viewModel.display.displayedItems.count : viewModel.pagination.pageSize
                var keptWindow = preservesWindow
                var result = try await fetchPage(
                    snapshot: snapshot, offset: offset, limit: limit,
                    libraryVersion: libraryVersion, payloadVersion: payloadVersion)
                if keptWindow && result.displayed.isEmpty {
                    // The window start is past the end (library shrank); fall back
                    // to a normal page-1 reload.
                    keptWindow = false
                    offset = 0
                    limit = viewModel.pagination.pageSize
                    result = try await fetchPage(
                        snapshot: snapshot, offset: offset, limit: limit,
                        libraryVersion: libraryVersion, payloadVersion: payloadVersion)
                }

                if Task.isCancelled { return }
                await MainActor.run {
                    viewModel.pagination.totalItemCount = result.totalCount
                    viewModel.pagination.isInitialLoad = false
                    viewModel.pagination.initialLoadFailed = false
                    if !keptWindow {
                        viewModel.pagination.resetWindow()
                    }
                    // Animate updates to content already on screen; the first
                    // paint is applied unanimated. A gridSettle spring over a
                    // whole fresh Home while images decode is a post-load hitch.
                    let applyResult = { [self] in
                        viewModel.display.applyFilterResult(result)
                        if snapshot.category == .home {
                            viewModel.display.homeLoaded = true
                        }
                    }
                    if isSoftUpdate {
                        AppTheme.Animation.with(AppTheme.Animation.gridSettle) {
                            applyResult()
                        }
                    } else {
                        applyResult()
                    }
                }
            } catch is CancellationError {
                // The replacement task owns the skeleton state.
            } catch {
                AppLogger.debug("Error filtering items: \(error)")
                await MainActor.run {
                    viewModel.pagination.isInitialLoad = false
                    viewModel.pagination.initialLoadFailed = true
                    AppErrorState.shared.surfaceError("Couldn't load your library — try refreshing")
                }
            }
        }
    }

    /// One paginated read with the current filter snapshot.
    private func fetchPage(
        snapshot: FilterSnapshot, offset: Int, limit: Int,
        libraryVersion: Int, payloadVersion: Int
    ) async throws -> PaginatedResult {
        try await filterActor.filterAndSort(
            category: snapshot.category,
            searchText: snapshot.searchText,
            sortOrder: snapshot.sortOrder,
            network: snapshot.networks,
            language: snapshot.languages,
            genre: snapshot.genres,
            year: snapshot.years,
            state: snapshot.states,
            badge: nil,
            provider: snapshot.providers,
            groupBy: snapshot.groupBy,
            collectionID: snapshot.collectionID,
            limit: limit,
            offset: offset,
            libraryVersion: libraryVersion,
            payloadVersion: payloadVersion
        )
    }

    func loadMoreItems() {
        guard !viewModel.pagination.isLoadingMore,
              !viewModel.pagination.isLoadingPrevious,
              viewModel.display.displayedItems.count + viewModel.pagination.droppedItemCount < viewModel.pagination.totalItemCount else { return }

        viewModel.pagination.isLoadingMore = true
        let upcomingHoisted = (viewModel.filter.selectedCategory == .upcoming && viewModel.collection.selectedCollectionID == nil)
            ? viewModel.display.featuredUpcomingItems.count
            : 0
        let nextOffset = viewModel.pagination.forwardOffset(
            displayedCount: viewModel.display.displayedItems.count,
            upcomingHoisted: upcomingHoisted
        )
        let snapshot = FilterSnapshot(from: viewModel)

        loadMoreTask?.cancel()
        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            do {
                let libraryVersion = MediaStateService.shared.libraryChangeToken
                let payloadVersion = MediaStateService.shared.fullRefreshToken
                let result = try await filterActor.filterAndSort(
                    category: snapshot.category,
                    searchText: snapshot.searchText,
                    sortOrder: snapshot.sortOrder,
                    network: snapshot.networks,
                    language: snapshot.languages,
                    genre: snapshot.genres,
                    year: snapshot.years,
                    state: snapshot.states,
                    badge: nil,
                    provider: snapshot.providers,
                    groupBy: snapshot.groupBy,
                    collectionID: snapshot.collectionID,
                    limit: viewModel.pagination.pageSize,
                    offset: nextOffset,
                    pageOnly: true,
                    libraryVersion: libraryVersion,
                    payloadVersion: payloadVersion
                )

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    // Do not animate an append plus a prefix trim while the user is
                    // already scrolling; the diff touches the whole lazy grid and is
                    // a classic source of hitches.
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        viewModel.display.displayedItems.append(contentsOf: result.displayed)
                        trimDisplayedWindow()
                    }
                    viewModel.pagination.isLoadingMore = false
                }

                let session = ImageCache.shared.beginPrewarmSession(scope: .libraryPagination)
                ImageCache.shared.prewarmImages(
                    result.displayed,
                    limit: 12,
                    targetSize: .thumbSmall,
                    priority: .low,
                    session: session
                )
            } catch {
                guard !Task.isCancelled else {
                    await MainActor.run { viewModel.pagination.isLoadingMore = false }
                    return
                }
                AppLogger.debug("Error loading more: \(error)")
                await MainActor.run {
                    viewModel.pagination.isLoadingMore = false
                    AppErrorState.shared.surfaceError("Couldn't load more titles")
                }
            }
        }
    }

    @MainActor
    private func trimDisplayedWindow() {
        let removed = viewModel.display.trimDisplayedPrefix(keeping: viewModel.pagination.maxRetainedItems)
        viewModel.pagination.droppedItemCount += removed
    }

    func loadPreviousItems() {
        guard !viewModel.pagination.isLoadingPrevious,
              !viewModel.pagination.isLoadingMore,
              viewModel.pagination.droppedItemCount > 0 else { return }

        viewModel.pagination.isLoadingPrevious = true
        let request = viewModel.pagination.previousPageRequest()
        let snapshot = FilterSnapshot(from: viewModel)

        loadPreviousTask?.cancel()
        loadPreviousTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await filterActor.filterAndSort(
                    category: snapshot.category,
                    searchText: snapshot.searchText,
                    sortOrder: snapshot.sortOrder,
                    network: snapshot.networks,
                    language: snapshot.languages,
                    genre: snapshot.genres,
                    year: snapshot.years,
                    state: snapshot.states,
                    badge: nil,
                    provider: snapshot.providers,
                    groupBy: snapshot.groupBy,
                    collectionID: snapshot.collectionID,
                    limit: request.limit,
                    offset: request.offset,
                    pageOnly: true,
                    libraryVersion: MediaStateService.shared.libraryChangeToken,
                    payloadVersion: MediaStateService.shared.fullRefreshToken
                )

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        viewModel.display.displayedItems.insert(contentsOf: result.displayed, at: 0)
                        viewModel.pagination.droppedItemCount = max(0, viewModel.pagination.droppedItemCount - result.displayed.count)
                    }
                    viewModel.pagination.isLoadingPrevious = false
                }

                let session = ImageCache.shared.beginPrewarmSession(scope: .libraryPagination)
                ImageCache.shared.prewarmImages(
                    result.displayed,
                    limit: 12,
                    targetSize: .thumbSmall,
                    priority: .low,
                    session: session
                )
            } catch {
                guard !Task.isCancelled else {
                    await MainActor.run { viewModel.pagination.isLoadingPrevious = false }
                    return
                }
                AppLogger.debug("Error loading previous titles: \(error)")
                await MainActor.run {
                    viewModel.pagination.isLoadingPrevious = false
                    AppErrorState.shared.surfaceError("Couldn't load earlier titles")
                }
            }
        }
    }

    func cancelTasks() {
        updateTask?.cancel()
        updateTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        loadPreviousTask?.cancel()
        loadPreviousTask = nil
    }
}
