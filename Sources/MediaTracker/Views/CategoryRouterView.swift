import SwiftUI
import SwiftData

struct CategoryRouterView: View {
    @Binding var sidebarSelection: SidebarItem?
    @Binding var isSearchActive: Bool
    var posterNamespace: Namespace.ID
    @Bindable var viewModel: MediaViewModel
    var modelContainer: ModelContainer
    var onLoadMore: (() -> Void)?
    var onLoadPrevious: (() -> Void)?
    var onCloseSearch: () -> Void = {}
    var refreshID: Int = 0

    var body: some View {
        ZStack {
            normalContent
                .opacity(isSearchActive ? 0 : 1)

            if isSearchActive {
                SearchView(
                    searchText: $viewModel.filter.searchText,
                    isSearchActive: $isSearchActive,
                    initialType: currentMediaType,
                    viewModel: viewModel,
                     onSelectLocal: { item in
                         viewModel.navigationPath.append(item.persistentModelID)
                     },
                     modelContainer: modelContainer,
                     onClose: onCloseSearch

                )
                .if(!AppThemeCoordinator.isReducingVisualEffects) {
                    $0.transition(.move(edge: .top).combined(with: .opacity))
                }
                .zIndex(1)
            }
        }
        .animation(AppTheme.Animation.fade, value: viewModel.filter.selectedCategory)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: isSearchActive)
    }

    @ViewBuilder
    private var normalContent: some View {
        let slideTransition: AnyTransition = AppThemeCoordinator.isReducingVisualEffects
            ? .identity
            : .opacity

        if sidebarSelection == .yearReview {
            YearReviewView(modelContainer: modelContainer) { id in
                viewModel.navigationPath.append(id)
            }
            .transition(slideTransition)
        } else if viewModel.filter.selectedCategory == .discover {
            DiscoveryHubView(namespace: posterNamespace, viewModel: viewModel) { filter in
                viewModel.navigationPath.append(filter)
            }
            .transition(slideTransition)
        } else if viewModel.filter.selectedCategory == .upcoming {
            ReleaseCalendarView(viewModel: viewModel, refreshID: refreshID, isSearchActive: isSearchActive)
                .transition(slideTransition)
        } else if viewModel.filter.selectedCategory == .onThisWeek {
            ThisWeekInHistoryView(modelContainer: modelContainer, refreshID: refreshID)
                .transition(slideTransition)
        } else if viewModel.filter.selectedCategory == .insights {
            InsightsView(refreshID: refreshID)
                .transition(slideTransition)
        } else if viewModel.filter.selectedCategory == .smartHub && viewModel.collection.selectedCollectionID == nil {
            SmartCollectionsHubView(selection: $sidebarSelection, refreshID: refreshID)
                .transition(slideTransition)
        } else {
            MainLibraryView(
                items: viewModel.display.displayedItems,
                isLoading: viewModel.pagination.isInitialLoad,
                loadFailed: viewModel.pagination.initialLoadFailed,
                featuredCarouselItems: viewModel.display.featuredUpcomingItems,
                recentlyAdded: viewModel.display.recentlyAddedItems,
                homeContinueWatching: viewModel.display.homeContinueWatchingItems,
                groupedItems: viewModel.display.groupedItems,
                recommendations: viewModel.display.recommendations,
                pickOfTheDay: viewModel.display.pickOfTheDay,
                selectedCategory: viewModel.filter.selectedCategory,
                // Freeze the grid's searchText while the overlay is open so
                // keystrokes don't re-eval MainLibraryView (opacity 0 anyway).
                searchText: isSearchActive ? "" : viewModel.filter.searchText,
                selectedNetworks: viewModel.filter.selectedNetworks,
                namespace: posterNamespace,
                onSelectHero: { metadata in
                    if let item = modelContainer.mainContext.model(for: metadata.id) as? MediaItem {
                        viewModel.navigationPath.append(item)
                    }
                },
                onNetworkSelected: { networks in
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        viewModel.filter.selectedNetworks = networks
                        viewModel.filterSubject.send()
                    }
                },
                onCategorySelected: { category in
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        viewModel.collection.selectedCollectionID = nil
                        viewModel.collection.selectedCollectionName = nil
                        sidebarSelection = .category(category)
                    }
                },
                onBack: {
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        sidebarSelection = .category(.smartHub)
                    }
                },
                onLoadMore: { onLoadMore?() },
                onLoadPrevious: { onLoadPrevious?() },
                onTrendingAdd: { result in
                    let typePrefix = result.type == .movie ? "movie" : "tv"
                    let uniqueID = "\(typePrefix)_\(result.id)"
                    let container = modelContainer
                    let viewModelCopy = viewModel

                    Task {
                        let service = BackgroundDataService(modelContainer: container)
                        let (id, isExisting) = await service.createNewMediaItem(
                            uniqueID: uniqueID,
                            tmdbID: Int(result.id) ?? 0,
                            type: result.type,
                            title: result.title,
                            overview: result.overview,
                            posterURL: result.posterURL,
                            releaseDateString: result.releaseDate
                        )
                        if isExisting {
                            AppErrorState.shared.showToast("Already in Library", style: .info)
                        } else {
                            AppErrorState.shared.showToast("Added to Library", style: .success)
                            FeedbackManager.shared.trigger(.addToLibrary)
                        }
                        if id != nil {
                            await MainActor.run {
                                // Refetch from main context to avoid cross-context
                                // PersistentIdentifier race (crash on property access).
                                let mainContext = container.mainContext
                                let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == uniqueID })
                                if let item = try? mainContext.fetch(descriptor).first {
                                    viewModelCopy.navigationPath.append(item)
                                }
                            }
                        }
                    }
                },
                viewModel: viewModel
            )
            .transition(slideTransition)
        }
    }

    private var currentMediaType: MediaType? {
        MediaType(rawValue: viewModel.filter.selectedCategory.rawValue)
    }
}
