import Foundation
import SwiftData

/// Owns library refresh/load-more task lifetimes and snapshots, keeping
/// `LibraryDetailView` focused on presentation and navigation.
@MainActor
final class LibraryRefreshCoordinator {
    let viewModel: MediaViewModel
    let modelContainer: ModelContainer

    private var updateTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?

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
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            guard let self else { return }
            if snapshot.category == .discover || snapshot.category == .insights || snapshot.category == .upcoming || (snapshot.category == .smartHub && snapshot.collectionID == nil) { return }

            let isSoftUpdate = !viewModel.display.displayedItems.isEmpty
                || (snapshot.category == .home && (!viewModel.display.homeContinueWatchingItems.isEmpty || !viewModel.display.groupedItems.isEmpty))

            if !isSoftUpdate {
                await MainActor.run {
                    viewModel.display.displayedItems = []
                    viewModel.pagination.isLoadingMore = false
                    viewModel.pagination.isInitialLoad = true
                }
            }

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
                    offset: 0,
                    libraryVersion: libraryVersion,
                    payloadVersion: payloadVersion
                )

                if Task.isCancelled { return }
                await MainActor.run {
                    viewModel.pagination.totalItemCount = result.totalCount
                    viewModel.pagination.isInitialLoad = false
                    AppTheme.Animation.with(AppTheme.Animation.gridSettle) {
                        viewModel.display.applyFilterResult(result)
                    }
                }
            } catch is CancellationError {
                // The replacement task owns the skeleton state.
            } catch {
                AppLogger.debug("Error filtering items: \(error)")
                await MainActor.run {
                    viewModel.pagination.isInitialLoad = false
                    AppErrorState.shared.surfaceError("Couldn't load your library — try refreshing")
                }
            }
        }
    }

    func loadMoreItems() {
        guard !viewModel.pagination.isLoadingMore,
              viewModel.display.displayedItems.count < viewModel.pagination.totalItemCount else { return }

        viewModel.pagination.isLoadingMore = true
        let upcomingHoisted = (viewModel.filter.selectedCategory == .upcoming && viewModel.collection.selectedCollectionID == nil)
            ? viewModel.display.featuredUpcomingItems.count
            : 0
        let nextOffset = viewModel.display.displayedItems.count + upcomingHoisted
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
                    AppTheme.Animation.with(AppTheme.Animation.gridSettle) {
                        viewModel.display.displayedItems.append(contentsOf: result.displayed)
                    }
                    viewModel.pagination.isLoadingMore = false
                }

                let session = ImageCache.shared.beginPrewarmSession()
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

    func cancelTasks() {
        updateTask?.cancel()
        updateTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
    }
}
