import SwiftData
import SwiftUI
import Combine

@MainActor
@Observable
class SearchViewModel {
    var movieResults: [MediaSearchResult] = [] { didSet { scheduleRecompute() } }
    var tvResults: [MediaSearchResult] = [] { didSet { scheduleRecompute() } }
    var filteredLocalResults: [MediaThumbnailMetadata] = []
    var personMatches: [TMDBPersonSearchEntry] = []
    var selectedPerson: TMDBPersonSearchEntry?
    var castCrewShowingAll: Bool = false
    var isSearching = false
    var isOfflineResultsOnly = false
    var errorMessage: String?
    var showError = false
    var displayCache: DisplayCache? {
        didSet {
            // Fires on any assignment (including same instance). Use
            // syncDisplayCache(_:) when re-assigning an identical reference
            // to skip a spurious recompute.
            scheduleRecompute()
        }
    }

    /// Assign only when the instance actually changes (identity check).
    func syncDisplayCache(_ cache: DisplayCache?) {
        if displayCache !== cache {
            displayCache = cache
        }
    }

    /// Filmography of the selected person with ownership flags (for the
    /// merged Cast & Crew grid). Entries already in the library have
    /// `isLocal: true` so the grid can badge them instead of hiding them.
    private(set) var castCrewResults: [(result: MediaSearchResult, isLocal: Bool)] = []

    static let castCrewCap = 30

    private var recomputeTask: Task<Void, Never>?
    private var refreshedItemDebounce: Task<Void, Never>?

    private func scheduleRecompute() {
        recomputeTask?.cancel()
        recomputeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 0)
            guard !Task.isCancelled else { return }
            recomputeAllWebResults()
        }
    }

    /// Batch metadata-refresh storms: one full re-search per quiet window instead of per item.
    func scheduleRefreshedItemRetrigger(text: String, selectedType: SearchType) {
        refreshedItemDebounce?.cancel()
        refreshedItemDebounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            guard !text.isEmpty else { return }
            triggerSearch(text: text, selectedType: selectedType)
        }
    }
    
    private(set) var allWebResults: [MediaSearchResult] = []
    
    private func recomputeAllWebResults() {
        let ids = displayCache?.libraryTMDBIDs ?? []
        let movies = ids.isEmpty ? movieResults : movieResults.filter { !ids.contains("movie_\($0.id)") }
        let tv = ids.isEmpty ? tvResults : tvResults.filter { !ids.contains("tv_\($0.id)") }
        let merged = Array(movies.prefix(15)) + Array(tv.prefix(15))
        allWebResults = rankWebResults(merged)
    }
    
    /// Relevance-rank merged API results with the same scorer used for library search.
    /// Title matches dominate; overview/genre matches add smaller weight. On equal scores,
    /// movie/TV results are interleaved so a relevant show isn't always buried after films.
    private func rankWebResults(_ results: [MediaSearchResult]) -> [MediaSearchResult] {
        guard results.contains(where: { $0.type == .movie }),
              results.contains(where: { $0.type == .tvShow }),
              !lastSearchTokens.isEmpty else { return results }

        let scorer = SearchScorer(tokens: lastSearchTokens)
        let movies = results.filter { $0.type == .movie }
        let tv = results.filter { $0.type == .tvShow }
        return interleave(movies: movies, tv: tv, scorer: scorer)
    }

    private func interleave(movies: [MediaSearchResult], tv: [MediaSearchResult], scorer: SearchScorer) -> [MediaSearchResult] {
        var result: [MediaSearchResult] = []
        let movieScores = movies.map { scorer.score(item: $0) }
        let tvScores = tv.map { scorer.score(item: $0) }
        var m = 0
        var t = 0
        var takeMovie = true

        while m < movies.count || t < tv.count {
            let movieScore = m < movies.count ? movieScores[m] : Int.min
            let tvScore = t < tv.count ? tvScores[t] : Int.min

            if movieScore > tvScore {
                result.append(movies[m]); m += 1
            } else if tvScore > movieScore {
                result.append(tv[t]); t += 1
            } else if m < movies.count && (takeMovie || t >= tv.count) {
                result.append(movies[m]); m += 1
                takeMovie.toggle()
            } else if t < tv.count {
                result.append(tv[t]); t += 1
                takeMovie.toggle()
            }
        }
        return result
    }
    
    private var searchTask: Task<Void, Never>?
    private let modelContainer: ModelContainer
    private var cancellables = Set<AnyCancellable>()
    private var lastSearchTokens: [String] = []

    private func getFilterActor() -> MediaFilterActor {
        MediaFilterActor.shared(modelContainer: modelContainer)
    }
    private let localSearchSubject = PassthroughSubject<(String, SearchType), Never>()
    private let webSearchSubject = PassthroughSubject<(String, SearchType), Never>()
    private var webSearchTask: Task<Void, Never>?

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        setupSearchDebounce()
    }

    private func setupSearchDebounce() {
        // Local library search: 200ms debounce. 50ms fired a full refinement on
        // nearly every keystroke burst while the shared filter actor also serves
        // load-more and Home.
        localSearchSubject
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] text, selectedType in
                self?.searchTask?.cancel()
                self?.searchTask = Task {
                    guard let self else { return }
                    self.lastSearchTokens = SearchScorer.tokenize(text)
                    let local = await self.performLocalSearch(text: text, selectedType: selectedType)
                    if !Task.isCancelled {
                        self.filteredLocalResults = local
                    }
                }
            }
            .store(in: &cancellables)

        // Web TMDB search: 250ms debounce prevents rate limit (429) backoffs during typing
        webSearchSubject
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] text, selectedType in
                self?.webSearchTask?.cancel()
                self?.webSearchTask = Task {
                    await self?.performWebSearch(text: text, selectedType: selectedType)
                }
            }
            .store(in: &cancellables)
    }

    func handleSearchTextChange(_ text: String, selectedType: SearchType) {
        if text.isEmpty {
            cancelAllSearchOperations()
        } else {
            localSearchSubject.send((text, selectedType))
            webSearchSubject.send((text, selectedType))
        }
    }

    func triggerSearch(text: String, selectedType: SearchType) {
        searchTask?.cancel()
        webSearchTask?.cancel()
        searchTask = Task {
            let local = await performLocalSearch(text: text, selectedType: selectedType)
            if !Task.isCancelled {
                self.filteredLocalResults = local
            }
        }
        webSearchTask = Task {
            await performWebSearch(text: text, selectedType: selectedType)
        }
    }
    
    func clearWebResults() {
        movieResults = []
        tvResults = []
        lastSearchTokens = []
    }

    /// User picked a specific person from the Cast & Crew picker.
    func selectPerson(_ person: TMDBPersonSearchEntry) {
        guard person.id != selectedPerson?.id else { return }
        selectedPerson = person
        isSearching = true
        Task {
            await loadCredits(for: person)
            isSearching = false
        }
    }

    private func loadCredits(for person: TMDBPersonSearchEntry) async {
        guard let personID = person.id,
              let credits = try? await APIClient.shared.fetchPersonCredits(personID: personID)
        else {
            movieResults = []
            tvResults = []
            castCrewResults = []
            return
        }

        // Compute ownership for the merged Cast & Crew grid.
        let ids = displayCache?.libraryTMDBIDs ?? []
        var seen = Set<String>()
        castCrewResults = credits.compactMap { result in
            let key = "\(result.type == .movie ? "movie" : "tv")_\(result.id)"
            guard seen.insert(key).inserted else { return nil }
            let isLocal = ids.contains(key)
            return (result, isLocal)
        }

        movieResults = credits.filter { $0.type == .movie }
        tvResults = credits.filter { $0.type == .tvShow }
        castCrewShowingAll = false
    }

    func cancelAllSearchOperations() {
        searchTask?.cancel()
        searchTask = nil
        webSearchTask?.cancel()
        webSearchTask = nil
        movieResults = []
        tvResults = []
        filteredLocalResults = []
        personMatches = []
        selectedPerson = nil
        castCrewResults = []
        isSearching = false
        lastSearchTokens = []
    }

    func cancelSearchTaskOnly() {
        searchTask?.cancel()
        searchTask = nil
        webSearchTask?.cancel()
        webSearchTask = nil
        isSearching = false
    }

    func performWebSearch(text: String, selectedType: SearchType) async {
        guard !SleepManager.shared.isAsleep else { return }
        
        isSearching = true
        isOfflineResultsOnly = false
        
        // Fetch latest library TMDB IDs directly from SQLite to guarantee accurate filtering.
        let filterActor = getFilterActor()
        // Must match `performLocalSearch`: the actor caches this set against
        // `libraryChangeToken`. A different formula here meant the cache was
        // either wrongly hit (stale IDs) or always missed.
        let libraryVersion = MediaStateService.shared.libraryChangeToken
        if let dbLibraryIDs = try? await filterActor.allLibraryTMDBIDs(version: libraryVersion) {
            await MainActor.run {
                if let display = self.displayCache {
                    display.libraryTMDBIDs = dbLibraryIDs
                }
            }
        }
        
        // 1. Try Cache First
        if let cached = await fetchCachedResults(query: text, type: selectedType) {
            self.movieResults = cached.filter { $0.type == .movie }
            self.tvResults = cached.filter { $0.type == .tvShow }

            if let first = aliasSearchTimestamp[text], Date().timeIntervalSince(first) < 300 {
                self.isSearching = false
                // Recent cache hit, not a failed network call. Labelling it offline
                // told the user the opposite of what happened.
                self.isOfflineResultsOnly = false
                return
            }
        }

        do {
            if selectedType == .castCrew {
                let matches = (try? await APIClient.shared.searchPeople(query: text)) ?? []
                if Task.isCancelled { return }

                self.personMatches = matches
                if let person = matches.first {
                    self.selectedPerson = person
                    await self.loadCredits(for: person)
                } else {
                    self.selectedPerson = nil
                    self.movieResults = []
                    self.tvResults = []
                    self.castCrewResults = []
                }
                self.isSearching = false
                // An empty people result is a valid answer, not an offline state.
                self.isOfflineResultsOnly = false
                return
            }

            async let webMovies: [MediaSearchResult]? = {
                if selectedType == .all || selectedType == .movie {
                    return try? await APIClient.shared.searchMovies(query: text)
                }
                return []
            }()

            async let webTV: [MediaSearchResult]? = {
                if selectedType == .all || selectedType == .tvShow {
                    return try? await APIClient.shared.searchTVShows(query: text)
                }
                return []
            }()

            let (movies, tv) = await (webMovies, webTV)

            if Task.isCancelled { return }

            var hasNewResults = false
            if let movies = movies {
                self.movieResults = movies
                hasNewResults = true
            }
            if let tv = tv {
                self.tvResults = tv
                hasNewResults = true
            }
            
            if movies == nil || tv == nil {
                self.errorMessage = "Offline or search failed. Displaying cached results."
                self.showError = true
            } else {
                self.errorMessage = nil
                self.showError = false
            }
            
            self.isSearching = false
            self.isOfflineResultsOnly = (movies == nil || tv == nil)
            
            // 2. Save to Cache only if we successfully retrieved new results
            if hasNewResults, let fetchedMovies = movies, let fetchedTV = tv {
                saveToCache(query: text, type: selectedType, results: fetchedMovies + fetchedTV)
            }
        }
    }

    private func performLocalSearch(text: String, selectedType: SearchType) async -> [MediaThumbnailMetadata] {
        let category: NavigationCategory
        switch selectedType {
        case .all, .castCrew: category = .all
        case .movie: category = .movie
        case .tvShow: category = .tvShow
        }
        let filterActor = getFilterActor()
        let libraryVersion = MediaStateService.shared.libraryChangeToken
        let payloadVersion = MediaStateService.shared.fullRefreshToken
        let result = try? await filterActor.filterAndSort(
            category: category,
            searchText: text,
            sortOrder: .alphabetical,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil,
            provider: [],
            limit: 500,
            offset: 0,
            libraryVersion: libraryVersion,
            payloadVersion: payloadVersion
        )
        return result?.displayed ?? []
    }

    private var aliasSearchTimestamp: [String: Date] = [:]
    /// Cap so the per-query timestamp map cannot grow unboundedly in long sessions.
    private let maxAliasTimestampEntries = 200

    private func fetchCachedResults(query: String, type: SearchType) async -> [MediaSearchResult]? {
        let key = "\(type.rawValue)_\(query)"
        let context = ModelContext(modelContainer)
        let descriptor = FetchDescriptor<SearchCacheEntity>(predicate: #Predicate { $0.key == key })

        if let cache = try? context.fetch(descriptor).first {
            // Check expiry (24 hours)
            if Date().timeIntervalSince(cache.timestamp) < (24 * 3600) {
                if aliasSearchTimestamp.count >= maxAliasTimestampEntries {
                    if let oldest = aliasSearchTimestamp.min(by: { $0.value < $1.value })?.key {
                        aliasSearchTimestamp.removeValue(forKey: oldest)
                    }
                }
                aliasSearchTimestamp[query] = cache.timestamp
                return try? JSONDecoder().decode([MediaSearchResult].self, from: cache.resultsData)
            }
        }
        return nil
    }

    private func saveToCache(query: String, type: SearchType, results: [MediaSearchResult]) {
        let container = modelContainer
        let key = "\(type.rawValue)_\(query)"
        
        // Use background task to not block UI
        Task.detached(priority: .background) { [container, key, query, type, results] in
            let context = ModelContext(container)
            // Remove old if exists
            try? context.delete(model: SearchCacheEntity.self, where: #Predicate { $0.key == key })
            
            if let data = try? JSONEncoder().encode(results) {
                let cache = SearchCacheEntity(query: query, type: type.rawValue, resultsData: data)
                context.insert(cache)
                // Intentional background-context save — SearchCacheEntity is not
                // on the main UI context; SaveCoordinator keys by ObjectIdentifier
                // and runs on MainActor, which would hop contexts incorrectly.
                context.saveReportingFailure()
            }
        }
    }

    func addMedia(_ result: MediaSearchResult, modelContext: ModelContext, onSuccess: @escaping @MainActor (MediaItem) -> Void) {
        FeedbackManager.shared.trigger(.addToLibrary)
        let typePrefix = result.type == .movie ? "movie" : "tv"
        let uniqueID = "\(typePrefix)_\(result.id)"

        // Prevent race condition (double-click)
        if DataService.shared.isProcessing(id: uniqueID) { return }
        DataService.shared.startProcessing(id: uniqueID)

        let container = modelContainer
        let tmdbID = Int(result.id) ?? 0
        let type = result.type
        let title = result.title
        let overview = result.overview
        let poster = result.posterURL
        let release = result.releaseDate
        
        Task {
            defer { DataService.shared.stopProcessing(id: uniqueID) }

            let fetchResult = await Task.detached(priority: .userInitiated) { () -> (id: PersistentIdentifier?, isExisting: Bool) in
                let service = BackgroundDataService(modelContainer: container)
                let result = await service.createNewMediaItem(
                    uniqueID: uniqueID, 
                    tmdbID: tmdbID, 
                    type: type, 
                    title: title, 
                    overview: overview, 
                    posterURL: poster, 
                    releaseDateString: release
                )

                // Sync Discovery Entities
                if let id = result.id {
                    let sync = DiscoverySyncService(modelContainer: container)
                    await sync.updateItemAdded(id)
                }
                
                return result
            }.value

            if fetchResult.isExisting {
                AppErrorState.shared.showToast("Title already in Library", style: .info)
            } else {
                AppErrorState.shared.showToast("Added to Library", style: .success)
            }
            
            if fetchResult.id != nil {
                var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == uniqueID })
                descriptor.fetchLimit = 1
                if let item = try? modelContext.fetch(descriptor).first {
                    onSuccess(item)
                }
            }
        }
    }
}
