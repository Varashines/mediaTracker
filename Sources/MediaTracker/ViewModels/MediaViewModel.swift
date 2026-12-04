import SwiftUI
import Combine

struct FilterSnapshot: Sendable, Hashable {
    let category: NavigationCategory
    let searchText: String
    let sortOrder: SortOrder
    let networks: [String]
    let languages: [String]
    let genres: [String]
    let years: [String]
    let states: [MediaState]
    let providers: [String]
    let groupBy: GroupBy
    let collectionID: UUID?

    @MainActor
    init(from viewModel: MediaViewModel) {
        self.category = viewModel.filter.selectedCategory
        self.searchText = viewModel.filter.searchText
        self.sortOrder = viewModel.filter.currentSortOrder
        self.networks = viewModel.filter.selectedNetworks
        self.languages = viewModel.filter.selectedLanguages
        self.genres = viewModel.filter.selectedGenres
        self.years = viewModel.filter.selectedYears
        self.states = viewModel.filter.selectedStates
        self.providers = viewModel.filter.selectedProviders
        self.groupBy = viewModel.filter.currentGroupBy
        self.collectionID = viewModel.collection.selectedCollectionID
    }
}

@Observable
@MainActor
class MediaViewModel {
    let filterSubject = PassthroughSubject<Void, Never>()
    var navigationPath = NavigationPath()

    var filter = FilterState()
    var pagination = PaginationState()
    var collection = CollectionState()
    var display = DisplayCache()
    var discovery = DiscoveryCache()
    var trendingMovies: [MediaSearchResult] = []
    var trendingShows: [MediaSearchResult] = []

    var onFilterUpdate: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private var trendingTask: Task<Void, Never>?
    private var recommendationsTask: Task<Void, Never>?
    private var recommendationsTaskGeneration = 0

    init() {
        filter.onChange = { [weak self] in
            self?.filterSubject.send()
        }
        filterSubject
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.onFilterUpdate?()
            }
            .store(in: &cancellables)
    }

    func navigationTitle(for category: NavigationCategory) -> String {
        if let colName = collection.selectedCollectionName {
            return colName
        }
        if let first = filter.selectedNetworks.first {
            return filter.selectedNetworks.count == 1 ? first : "Merged Studios"
        }
        if let lang = filter.selectedLanguages.first {
            return Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
        }
        return category.title
    }

    func fetchTrendingIfNeeded() {
        guard trendingMovies.isEmpty || trendingShows.isEmpty else { return }
        trendingTask?.cancel()
        trendingTask = Task { [weak self] in
            async let movies = APIClient.shared.fetchTrendingMovies()
            async let shows = APIClient.shared.fetchTrendingTVShows()
            let m = (try? await movies) ?? []
            let s = (try? await shows) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.trendingMovies = m
                self?.trendingShows = s
            }
        }
    }

    func fetchRecommendationsIfNeeded(
        actor: MediaFilterActor,
        forceRefresh: Bool = false,
        reloadExisting: Bool = false
    ) {
        if reloadExisting {
            // A background recompute has just refreshed the in-memory picks.
            // Re-read them even though the visible row is already populated.
            guard recommendationsTask == nil else { return }
        } else if !forceRefresh {
            guard display.recommendations.isEmpty else {
                display.recommendationsFetched = true
                return
            }
            guard recommendationsTask == nil else { return }
        } else {
            recommendationsTask?.cancel()
        }

        recommendationsTaskGeneration += 1
        let generation = recommendationsTaskGeneration
        recommendationsTask = Task { [weak self] in
            let recs = await actor.fetchRecommendations(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.recommendationsTaskGeneration == generation else { return }
                self.recommendationsTask = nil
                self.display.recommendations = recs
                self.display.recommendationsFetched = true
                let session = ImageCache.shared.beginPrewarmSession(scope: .recommendations)
                ImageCache.shared.prewarmImages(recs, limit: 6, targetSize: .thumbSmall, priority: .low, session: session)
                let backdrops = recs.prefix(6).compactMap(\.cardBackdropURL).compactMap(URL.init(string:))
                ImageCache.shared.prewarmImages(urls: backdrops, targetSize: .backdropCompact, priority: .low, session: session)
            }
        }
    }

    private var pickOfTheDayTask: Task<Void, Never>?

    func fetchPickOfTheDayIfNeeded(actor: MediaFilterActor) {
        guard display.pickOfTheDay.isEmpty, pickOfTheDayTask == nil else { return }
        pickOfTheDayTask = Task { [weak self] in
            let picks = (try? await actor.fetchPickOfTheDay()) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.display.pickOfTheDay = picks
                self?.pickOfTheDayTask = nil
            }
        }
    }

    func purgeSleepCache() {
        pickOfTheDayTask?.cancel()
        pickOfTheDayTask = nil
        // Keep lightweight value snapshots so wake-up never reveals a false
        // empty Home/library while the refresh is in flight. Expensive image,
        // network, filter, and derived-stat caches are cleared by ContentView.
        discovery.purgeAll()
        ImageCache.shared.cancelPrewarming()
    }
}
