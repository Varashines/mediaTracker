import Foundation

enum APIError: Error, LocalizedError {
    case missingApiKey(String)
    case invalidResponse
    case requestFailed(Int)
    /// Same as `requestFailed` but carries the server's response body, so PostgREST
    /// errors (which name the offending column/constraint) aren't reduced to "400".
    case requestFailedWithBody(Int, String)
    case rateLimited

    var errorDescription: String? {
        switch self {
        case .missingApiKey(let service): return "\(service) API Key is missing. Please check Settings."
        case .invalidResponse: return "Received an invalid response from the server."
        case .requestFailed(let code): return "Request failed with status code: \(code)"
        case .requestFailedWithBody(let code, let body):
            return "Request failed (\(code)): \(body)"
        case .rateLimited: return "Rate limit exceeded. Retrying..."
        }
    }
}

actor APIClient {
    static let shared = APIClient()
    private let decoder = JSONDecoder()
    
    // Precomputed once at init to avoid repeated synchronous filesystem checks on every cache read/write
    nonisolated let cacheFolder: URL
    
    private let apiURLCache = URLCache(
        memoryCapacity: 8 * 1024 * 1024,
        diskCapacity: 128 * 1024 * 1024,
        directory: nil
    )
    
    private(set) var session: URLSession

    // Phase 2: Search Cache (LRU-evicted, max 20 entries)
    private var inFlightTasks: [String: Task<[MediaSearchResult], Error>] = [:]
    private var searchCache: [String: [MediaSearchResult]] = [:]
    private var lastSearchTime: [String: Date] = [:]
    private let cacheExpiry: TimeInterval = 300 // 5 minutes
    private let maxSearchCacheSize = 20

    // In-flight task coalescing: prevents concurrent duplicate network requests for the same resource
    private var inFlightMovieDetails: [Int: Task<MovieDetailsResult, Error>] = [:]
    private var inFlightTVDetails: [Int: Task<TVDetailsResult, Error>] = [:]
    private var inFlightSeasonDetails: [String: Task<[TVEpisodeResult], Error>] = [:]
    private var inFlightSeasonAggregateCredits: [String: Task<[SeasonAggregateCastResult], Error>] = [:]
    private var inFlightImageFetches: [String: Task<TMDBImagesResponse, Error>] = [:]
    
    private nonisolated var tmdbApiKey: String { Secrets.value(for: .tmdb) }
    private nonisolated var omdbApiKey: String { Secrets.value(for: .omdb) }

    // Trending cache (1-hour TTL)
    private var trendingMoviesCache: (data: [MediaSearchResult], timestamp: Date)?
    private var trendingTVCache: (data: [MediaSearchResult], timestamp: Date)?
    private let trendingCacheTTL: TimeInterval = 3600

    // In-memory watch provider cache (populated during processMovieDetails/processTVDetails)
    private var providerCache: [Int: [WatchProviderResult]] = [:]
    /// Insertion order for LRU-style eviction so the cache cannot grow unboundedly.
    private var providerCacheOrder: [Int] = []
    private let maxProviderCacheSize = 300

    private func cacheProviders(_ providers: [WatchProviderResult], for tmdbID: Int) {
        if providerCache[tmdbID] == nil {
            providerCacheOrder.append(tmdbID)
            if providerCacheOrder.count > maxProviderCacheSize {
                let evicted = providerCacheOrder.removeFirst()
                providerCache.removeValue(forKey: evicted)
            }
        }
        providerCache[tmdbID] = providers
    }

    init(testing session: URLSession) {
        self.session = session
        let paths = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let base = paths.first ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("api_details_cache_test")
        self.cacheFolder = folder
    }

    init() {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .useProtocolCachePolicy
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 12
        config.waitsForConnectivity = true
        config.urlCache = apiURLCache
        self.session = URLSession(configuration: config)
        
        let paths = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let base = paths.first ?? FileManager.default.temporaryDirectory
        let appDirectory = try? StoreLocation.dataDirectory()
        let folder = appDirectory?.appendingPathComponent("APICache", isDirectory: true)
            ?? base.appendingPathComponent("api_details_cache")
        let legacyFolder = base.appendingPathComponent("api_details_cache")
        if Bundle.main.bundleIdentifier == "com.vara.mediatracker" {
            if !FileManager.default.fileExists(atPath: folder.path),
               FileManager.default.fileExists(atPath: legacyFolder.path) {
                try? FileManager.default.moveItem(at: legacyFolder, to: folder)
            } else if FileManager.default.fileExists(atPath: legacyFolder.path) {
                // The old location was a disposable cache. The app-owned folder
                // already exists, so retaining a second copy only wastes disk.
                try? FileManager.default.removeItem(at: legacyFolder)
            }
        }
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        self.cacheFolder = folder
        Task(priority: .utility) {
            await FileIOActor.shared.run {
                DiskCachePruner.prune(directory: folder)
            }
        }
    }

    func configureForTesting(session: URLSession) {
        self.session = session
    }

    private func clearSearchCache() {
        searchCache.removeAll()
        lastSearchTime.removeAll()
        providerCache.removeAll()
        providerCacheOrder.removeAll()
    }

    private func evictOldestSearchCacheEntry() {
        guard let oldestKey = lastSearchTime.min(by: { $0.value < $1.value })?.key else { return }
        searchCache.removeValue(forKey: oldestKey)
        lastSearchTime.removeValue(forKey: oldestKey)
    }

    private func searchCacheKey(prefix: String, query: String) -> String {
        let safeQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_."))) ?? "query"
        return "\(prefix)_\(safeQuery)"
    }

    func clearMemoryCaches() {
        clearSearchCache()
        trendingMoviesCache = nil
        trendingTVCache = nil
        apiURLCache.removeAllCachedResponses()
    }

    nonisolated var isTMDBConfigured: Bool {
        Secrets.has(.tmdb)
    }
    
    private nonisolated func isJWTToken(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 40 && trimmed.hasPrefix("ey")
    }

    private nonisolated func tmdbRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        includeLanguageAndRegion: Bool = true
    ) throws -> URLRequest {
        let key = tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw APIError.missingApiKey("TMDB") }
        
        let region = Locale.current.region?.identifier ?? "US"
        let languageCode = Locale.current.language.languageCode?.identifier ?? "en"
        let language = "\(languageCode)-\(region)"
        
        var components = URLComponents(string: "https://api.themoviedb.org/3\(path)")
        // `/images` treats `language` as an image filter, so sending the UI locale there returned
        // an empty poster list for every title — 15 posters without it, 0 with it. Only the calls
        // that want localized text pass it.
        var items = includeLanguageAndRegion
            ? [
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "region", value: region)
            ]
            : []
        let isBearer = isJWTToken(key)
        if !isBearer {
            items.insert(URLQueryItem(name: "api_key", value: key), at: 0)
        }
        items.append(contentsOf: queryItems)
        
        let percentEncodedItems = items.map { item -> URLQueryItem in
            let encodedName = item.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)?
                .replacingOccurrences(of: "/", with: "%2F") ?? item.name
            let encodedValue = item.value?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)?
                .replacingOccurrences(of: "/", with: "%2F")
            return URLQueryItem(name: encodedName, value: encodedValue)
        }
        components?.percentEncodedQueryItems = percentEncodedItems
        
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        if isBearer {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private nonisolated func tmdbURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        return try tmdbRequest(path: path, queryItems: queryItems).url ?? (try {
            guard let url = URL(string: "https://api.themoviedb.org/3\(path)") else { throw URLError(.badURL) }
            return url
        }())
    }

    // MARK: - Disk Cache Helpers
    private func getCachedData(forKey key: String, ttl: TimeInterval = .days7) async -> Data? {
        let fileURL = cacheFolder.appendingPathComponent(key)

        return await FileIOActor.shared.run {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let modificationDate = attributes[.modificationDate] as? Date,
                  Date().timeIntervalSince(modificationDate) < ttl else {
                return nil
            }
            return try? Data(contentsOf: fileURL)
        }
    }

    private nonisolated func saveToCache(data: Data, forKey key: String) {
        let fileURL = cacheFolder.appendingPathComponent(key)
        Task(priority: .utility) {
            await FileIOActor.shared.run {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    nonisolated func removeCachedResponse(forKey key: String) {
        let fileURL = cacheFolder.appendingPathComponent(key)
        try? FileManager.default.removeItem(at: fileURL)
    }

    nonisolated func clearDiskCache() async {
        let folder = cacheFolder
        await FileIOActor.shared.run {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil
            ) else { return }
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func dataFromTMDB(
        path: String,
        queryItems: [URLQueryItem] = [],
        force: Bool = false
    ) async throws -> (Data, URLResponse) {
        var request = try tmdbRequest(path: path, queryItems: queryItems)
        if force {
            // Clearing our JSON cache is not enough: URLSession can still satisfy
            // the request from its own HTTP cache, including stale null artwork.
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        return try await session.data(for: request)
    }

    // MARK: - Generic Search
    private func parseQueryAndYear(from text: String) -> (query: String, year: String?) {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count > 1, let lastPart = parts.last, lastPart.count == 4, Int(lastPart) != nil {
            let query = parts.dropLast().joined(separator: ", ")
            return (query, lastPart)
        }
        return (text, nil)
    }

    private func searchTMDB<T: Codable & TMDBMedia & Sendable>(path: String, query: String, year: String? = nil) async throws -> [T] {
        return try await executeWithRetry {
            var queryItems = [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "include_adult", value: "false")
            ]
            
            if let year = year {
                // TMDB uses different keys for year based on search type
                let yearKey = path.contains("movie") ? "primary_release_year" : "first_air_date_year"
                queryItems.append(URLQueryItem(name: yearKey, value: year))
            }
            
            let (data, response) = try await self.dataFromTMDB(path: path, queryItems: queryItems)
            try self.validateResponse(response)
            let decoded = try self.decoder.decode(TMDBGenericResponse<T>.self, from: data)
            return decoded.results
        }
    }

    func searchMovies(query: String) async throws -> [MediaSearchResult] {
        try await searchMedia(TMDBMovie.self, prefix: "search_movie", path: "/search/movie", query: query)
    }

    func searchTVShows(query: String) async throws -> [MediaSearchResult] {
        try await searchMedia(TMDBTV.self, prefix: "search_tv", path: "/search/tv", query: query)
    }

    /// Shared movie/TV search pipeline: TTL memory cache → in-flight coalescing →
    /// disk cache → TMDB fetch.
    private func searchMedia<T: Codable & TMDBMedia & Sendable>(_ type: T.Type, prefix: String, path: String, query: String) async throws -> [MediaSearchResult] {
        let (cleanQuery, year) = parseQueryAndYear(from: query)
        let cacheKey = searchCacheKey(prefix: prefix, query: query)

        if let date = lastSearchTime[cacheKey], Date().timeIntervalSince(date) < cacheExpiry {
            return searchCache[cacheKey] ?? []
        }

        if let inFlight = inFlightTasks[cacheKey] {
            return try await inFlight.value
        }

        let task = Task {
            // Phase 3: Disk Cache check for searches
            if let cachedData = await getCachedData(forKey: "\(cacheKey).json"),
               let results = try? decoder.decode([MediaSearchResult].self, from: cachedData) {
                return results
            }

            let results: [T] = try await searchTMDB(path: path, query: cleanQuery, year: year)
            let final = results.map { $0.toSearchResult() }

            if let encoded = try? JSONEncoder().encode(final) {
                saveToCache(data: encoded, forKey: "\(cacheKey).json")
            }
            return final
        }

        inFlightTasks[cacheKey] = task

        do {
            let results = try await task.value
            inFlightTasks[cacheKey] = nil
            if searchCache.count >= maxSearchCacheSize {
                evictOldestSearchCacheEntry()
            }
            searchCache[cacheKey] = results
            lastSearchTime[cacheKey] = Date()
            return results
        } catch {
            inFlightTasks[cacheKey] = nil
            throw error
        }
    }
    
    // MARK: - Details

    func fetchMovieDetails(tmdbID: Int, force: Bool = false) async throws -> MovieDetailsResult {
        let cacheKey = "movie_details_v2_\(tmdbID).json"
        if force {
            removeCachedResponse(forKey: cacheKey)
        } else if let cachedData = await getCachedData(forKey: cacheKey, ttl: 7 * .secondsInDay),
           let details = try? decoder.decode(TMDBMovieDetailsResponse.self, from: cachedData) {
            let result = processMovieDetails(details)
            if !result.streamingProviders.isEmpty { cacheProviders(result.streamingProviders, for: tmdbID) }
            return result
        }

        if !force, let existing = inFlightMovieDetails[tmdbID] {
            return try await existing.value
        }
        let task = Task<MovieDetailsResult, Error> {
            defer { self.inFlightMovieDetails.removeValue(forKey: tmdbID) }
            let result = try await self.executeWithRetry {
                let appendParts = force ? "credits,release_dates,external_ids,videos,watch/providers" : "credits,external_ids,videos,watch/providers"
                let (data, response) = try await self.dataFromTMDB(path: "/movie/\(tmdbID)", queryItems: [URLQueryItem(name: "append_to_response", value: appendParts)], force: force)
                try self.validateResponse(response)
                self.saveToCache(data: data, forKey: cacheKey)
                let details = try self.decoder.decode(TMDBMovieDetailsResponse.self, from: data)
                return self.processMovieDetails(details)
            }
            if !result.streamingProviders.isEmpty { self.cacheProviders(result.streamingProviders, for: tmdbID) }
            return result
        }
        inFlightMovieDetails[tmdbID] = task
        return try await task.value
    }

    private nonisolated func processMovieDetails(_ details: TMDBMovieDetailsResponse) -> MovieDetailsResult {
        let cast: [CastMemberResult] = details.credits?.cast.prefix(30).compactMap { member in
            guard let name = member.name, !name.isEmpty else { return nil }
            return CastMemberResult(name: name, character: member.character ?? "Unknown", profilePath: member.profile_path, order: member.order)
        } ?? []
        
        let directors: [CastMemberResult] = details.credits?.crew?.filter { $0.job == "Director" }.compactMap { member in
            guard let name = member.name, !name.isEmpty else { return nil }
            return CastMemberResult(name: name, character: "Director", profilePath: member.profile_path, order: -1)
        } ?? []
        
        // Phase 3: Dynamic release date prioritization
        var finalReleaseDate = details.release_date
        let region = Locale.current.region?.identifier ?? "US"
        
        if let releaseDates = details.release_dates?.results {
            if let local = releaseDates.first(where: { $0.iso_3166_1 == region }),
               let localDate = local.release_dates.first {
                finalReleaseDate = localDate.release_date.prefix(10).description
            } else if let us = releaseDates.first(where: { $0.iso_3166_1 == "US" }),
                    let theatrical = us.release_dates.first(where: { $0.type == 3 }) {
                finalReleaseDate = theatrical.release_date.prefix(10).description
            }
        }
        
        let productionCompanies = details.production_companies?.map {
            ProductionCompanyResult(name: $0.name, logoPath: $0.logo_path)
        } ?? []
        
        let imdbID = details.external_ids?.imdb_id
        let trailerKey = Self.extractTrailerKey(from: details.videos)

        return MovieDetailsResult(
            runtime: details.runtime,
            title: details.title, 
            genres: details.genres.map { $0.name }, 
            voteAverage: details.vote_average, 
            rottenTomatoesScore: nil,
            imdbID: imdbID,
            releaseDate: finalReleaseDate, 
            backdropPath: details.backdrop_path, 
            posterPath: details.poster_path, 
            overview: details.overview,
            originalLanguage: details.original_language, 
            status: details.status,
            cast: Array(cast), 
            directors: directors,
            productionCompanies: productionCompanies,
            trailerKey: trailerKey,
            streamingProviders: extractWatchProviders(from: details.watch_providers)
        )
    }

    private static func extractTrailerKey(from videoResponse: TMDBVideoResponse?) -> String? {
        guard let videos = videoResponse?.results else {
            AppLogger.debug("🎬 No video response", logger: AppLogger.network)
            return nil
        }
        AppLogger.debug("🎬 Found \(videos.count) videos: \(videos.map { "\($0.type)|\($0.site)|\($0.official ?? false)" })", logger: AppLogger.network)
        let trailer = videos.first { $0.site == "YouTube" && $0.type == "Trailer" && $0.official == true }
            ?? videos.first { $0.site == "YouTube" && $0.type == "Trailer" }
            ?? videos.first { $0.site == "YouTube" && $0.type == "Teaser" && $0.official == true }
            ?? videos.first { $0.site == "YouTube" && $0.type == "Teaser" }
            ?? videos.first { $0.site == "YouTube" }
        AppLogger.debug("🎬 Selected trailer: \(trailer?.key ?? "none")", logger: AppLogger.network)
        return trailer?.key
    }

    func fetchTVDetails(tmdbID: Int, force: Bool = false) async throws -> TVDetailsResult {
        let cacheKey = "tv_details_v2_\(tmdbID).json"
        if force {
            removeCachedResponse(forKey: cacheKey)
        } else if let cachedData = await getCachedData(forKey: cacheKey, ttl: 7 * .secondsInDay),
           let d = try? decoder.decode(TMDBTVDetailsResponse.self, from: cachedData) {
            let result = processTVDetails(d)
            if !result.streamingProviders.isEmpty { cacheProviders(result.streamingProviders, for: tmdbID) }
            return result
        }

        // Coalesce concurrent in-flight requests for the same show to share one network call
        // Only coalesce non-force requests — force requests always fetch fresh data
        if !force, let existing = inFlightTVDetails[tmdbID] {
            return try await existing.value
        }
        let task = Task<TVDetailsResult, Error> {
            defer { self.inFlightTVDetails.removeValue(forKey: tmdbID) }
            let result = try await self.executeWithRetry {
                let (data, response) = try await self.dataFromTMDB(path: "/tv/\(tmdbID)", queryItems: [URLQueryItem(name: "append_to_response", value: "external_ids,credits,aggregate_credits,videos,watch/providers")], force: force)
                try self.validateResponse(response)
                self.saveToCache(data: data, forKey: cacheKey)
                let d = try self.decoder.decode(TMDBTVDetailsResponse.self, from: data)
                return self.processTVDetails(d)
            }
            if !result.streamingProviders.isEmpty { self.cacheProviders(result.streamingProviders, for: tmdbID) }
            return result
        }
        inFlightTVDetails[tmdbID] = task
        return try await task.value
    }

    private nonisolated func processTVDetails(_ d: TMDBTVDetailsResponse) -> TVDetailsResult {
        let cast: [CastMemberResult]
        
        if let aggregate = d.aggregate_credits {
            // Sort by episode count descending to ensure leads (like Steve Carell) appear first
            let sortedAggregate = aggregate.cast.sorted { $0.total_episode_count > $1.total_episode_count }
            cast = sortedAggregate.prefix(30).compactMap { member in
                guard let name = member.name, !name.isEmpty else { return nil }
                let character = member.roles.first?.character ?? "Unknown"
                return CastMemberResult(name: name, character: character, profilePath: member.profile_path, order: member.order)
            }
        } else {
            cast = d.credits?.cast.prefix(15).compactMap { member in
                guard let name = member.name, !name.isEmpty else { return nil }
                return CastMemberResult(name: name, character: member.character ?? "Unknown", profilePath: member.profile_path, order: member.order)
            } ?? []
        }
        
        var creators: [CastMemberResult] = []
        if let createdBy = d.created_by {
            creators = createdBy.compactMap { p in
                guard let name = p.name, !name.isEmpty else { return nil }
                return CastMemberResult(name: name, character: "Creator", profilePath: p.profile_path, order: -1)
            }
        }

        if creators.isEmpty {
            let crew = d.aggregate_credits?.crew ?? d.credits?.crew ?? []
            let showrunners = crew.compactMap { member -> (name: String, job: String, profilePath: String?)? in
                guard let name = member.name, !name.isEmpty else { return nil }
                guard let job = member.job?.lowercased() else { return nil }
                if job == "creator" || job == "showrunner" || job == "executive producer" || job == "director" {
                    return (name: name, job: member.job ?? "Creator", profilePath: member.profile_path)
                }
                return nil
            }
            var seen = Set<String>()
            for member in showrunners {
                if !seen.contains(member.name) {
                    seen.insert(member.name)
                    creators.append(CastMemberResult(name: member.name, character: member.job, profilePath: member.profilePath, order: -1))
                    if creators.count >= 3 { break }
                }
            }
        }
        let network = d.networks?.first?.name
        
        let imdbID = d.external_ids?.imdb_id
        let trailerKey = Self.extractTrailerKey(from: d.videos)

        return TVDetailsResult(
            status: d.status ?? "Ended",
            name: d.name,
            voteAverage: d.vote_average,
            imdbID: imdbID,
            genres: d.genres?.compactMap { $0.name } ?? [],
            backdropPath: d.backdrop_path,
            posterPath: d.poster_path,
            overview: d.overview,
            network: network,
            networkLogoPath: d.networks?.first?.logo_path,
            productionCompanies: d.production_companies?.map { $0.name } ?? [],
            originalLanguage: d.original_language,
            seasons: d.seasons ?? [],
            numberOfSeasons: d.number_of_seasons,
            numberOfEpisodes: d.number_of_episodes,
            firstAirDate: d.first_air_date,
            nextEpisodeDate: d.next_episode_to_air?.air_date,
            nextEpisodeNumber: d.next_episode_to_air?.episode_number,
            nextSeasonNumber: d.next_episode_to_air?.season_number,
            tvdbID: d.external_ids?.tvdb_id,
            cast: Array(cast),
            creators: creators,
            trailerKey: trailerKey,
            streamingProviders: extractWatchProviders(from: d.watch_providers)
        )
    }
    
    static func tmdbImageURL(path: String?, size: String = "w780") -> String? {
        guard let path = path else { return nil }
        return "https://image.tmdb.org/t/p/\(size)\(path)"
    }

    func fetchWatchProviders(tmdbID: Int, type: MediaType) async -> [WatchProviderResult] {
        // Primary: in-memory cache (populated during fetchMovieDetails/fetchTVDetails)
        if let cached = providerCache[tmdbID], !cached.isEmpty {
            return cached
        }
        // Fallback 1: disk cache (for items refreshed before this session)
        let cacheKey = type == .movie ? "movie_details_v2_\(tmdbID).json" : "tv_details_v2_\(tmdbID).json"
        if let cachedData = await getCachedData(forKey: cacheKey, ttl: 7 * .secondsInDay) {
            if type == .movie {
                if let d = try? decoder.decode(TMDBMovieDetailsResponse.self, from: cachedData) {
                    let providers = extractWatchProviders(from: d.watch_providers)
                    if !providers.isEmpty {
                        cacheProviders(providers, for: tmdbID)
                        return providers
                    }
                }
            } else {
                if let d = try? decoder.decode(TMDBTVDetailsResponse.self, from: cachedData) {
                    let providers = extractWatchProviders(from: d.watch_providers)
                    if !providers.isEmpty {
                        cacheProviders(providers, for: tmdbID)
                        return providers
                    }
                }
            }
        }
        
        // Fallback 2: dedicated watch providers endpoint
        let path = type == .movie ? "/movie/\(tmdbID)/watch/providers" : "/tv/\(tmdbID)/watch/providers"
        do {
            // `tmdbRequest`, not `tmdbURL`: the URL alone loses the Authorization header that a
            // v4 read token needs, and TMDB answers 401 to every such call.
            let request = try tmdbRequest(path: path)
            let (data, response) = try await session.data(for: request)
            try validateResponse(response)
            let decoded = try decoder.decode(TMDBWatchProvidersResponse.self, from: data)
            let providers = extractWatchProviders(from: decoded)
            cacheProviders(providers, for: tmdbID)
            return providers
        } catch {
            AppLogger.warning("Failed to fetch watch providers online for \(type) \(tmdbID): \(error)", logger: AppLogger.background)
            return []
        }
    }

    func fetchSeasonDetails(tmdbID: Int, seasonNumber: Int, force: Bool = false) async throws -> [TVEpisodeResult] {
        let cacheKey = "season_details_\(tmdbID)_\(seasonNumber).json"
        // `force` is part of the key: a forced refresh must not join an in-flight
        // cached read (it would return the stale season the caller is bypassing).
        let coalescingKey = "\(cacheKey)|force=\(force)"

        // Check disk cache first (24h TTL for season data, or 7-day if not force)
        let ttl: TimeInterval = force ? -1 : 7 * .secondsInDay
        if let cachedData = await getCachedData(forKey: cacheKey, ttl: ttl),
           let decoded = try? decoder.decode(TMDBSeasonResponse.self, from: cachedData) {
            return decoded.episodes.map {
                TVEpisodeResult(episodeNumber: $0.episode_number, name: $0.name, overview: $0.overview, airDate: $0.air_date, runtime: $0.runtime)
            }
        }

        // Coalesce concurrent in-flight requests for the same season
        if let existing = inFlightSeasonDetails[coalescingKey] {
            return try await existing.value
        }
        let task = Task<[TVEpisodeResult], Error> {
            defer { self.inFlightSeasonDetails.removeValue(forKey: coalescingKey) }
            do {
                return try await self.executeWithRetry {
                    let (data, response) = try await self.dataFromTMDB(path: "/tv/\(tmdbID)/season/\(seasonNumber)", force: force)
                    try self.validateResponse(response)
                    self.saveToCache(data: data, forKey: cacheKey)
                    let decoded = try self.decoder.decode(TMDBSeasonResponse.self, from: data)
                    return decoded.episodes.map {
                        TVEpisodeResult(episodeNumber: $0.episode_number, name: $0.name, overview: $0.overview, airDate: $0.air_date, runtime: $0.runtime)
                    }
                }
            } catch APIError.requestFailed(let code) where code == 404 {
                // TMDB often 404s for Season 0 (Specials) if it's listed in the brief but has no episodes yet.
                AppLogger.debug("ℹ️ Season details not found (404) for show \(tmdbID), season \(seasonNumber). Returning empty.", logger: AppLogger.network)
                return []
            }
        }
        inFlightSeasonDetails[coalescingKey] = task
        return try await task.value
    }

    /// Full episode details, fetched on demand for share cards. The season
    /// endpoint only returns the brief fields, so the still image is not
    /// otherwise available without persisting it on `TVEpisode`.
    func fetchEpisodeDetails(
        tmdbID: Int,
        seasonNumber: Int,
        episodeNumber: Int,
        force: Bool = false
    ) async throws -> TMDBEpisodeDetails {
        let cacheKey = "episode_details_\(tmdbID)_\(seasonNumber)_\(episodeNumber).json"
        if !force,
           let cachedData = await getCachedData(forKey: cacheKey, ttl: .days7),
           let decoded = try? decoder.decode(TMDBEpisodeDetails.self, from: cachedData) {
            return decoded
        }

        return try await executeWithRetry {
            let (data, response) = try await self.dataFromTMDB(
                path: "/tv/\(tmdbID)/season/\(seasonNumber)/episode/\(episodeNumber)",
                force: force
            )
            try self.validateResponse(response)
            self.saveToCache(data: data, forKey: cacheKey)
            return try self.decoder.decode(TMDBEpisodeDetails.self, from: data)
        }
    }

    /// Fetches per-season aggregate credits (regulars + supporting cast with
    /// per-season episode counts) from /tv/{id}/season/{n}/aggregate_credits.
    func fetchSeasonAggregateCredits(tmdbID: Int, seasonNumber: Int, force: Bool = false) async throws -> [SeasonAggregateCastResult] {
        let cacheKey = "season_agg_credits_\(tmdbID)_\(seasonNumber).json"
        // Same reason as season details: do not let a forced caller join a cached read.
        let coalescingKey = "\(cacheKey)|force=\(force)"

        let ttl: TimeInterval = force ? -1 : 7 * .secondsInDay
        if let cachedData = await getCachedData(forKey: cacheKey, ttl: ttl),
           let decoded = try? decoder.decode(TMDBAggregateCreditsResponse.self, from: cachedData) {
            return Self.mapSeasonAggregate(decoded)
        }

        if let existing = inFlightSeasonAggregateCredits[coalescingKey] {
            return try await existing.value
        }
        let task = Task<[SeasonAggregateCastResult], Error> {
            defer { self.inFlightSeasonAggregateCredits.removeValue(forKey: coalescingKey) }
            do {
                return try await self.executeWithRetry {
                    let (data, response) = try await self.dataFromTMDB(path: "/tv/\(tmdbID)/season/\(seasonNumber)/aggregate_credits", force: force)
                    try self.validateResponse(response)
                    self.saveToCache(data: data, forKey: cacheKey)
                    let decoded = try self.decoder.decode(TMDBAggregateCreditsResponse.self, from: data)
                    return Self.mapSeasonAggregate(decoded)
                }
            } catch APIError.requestFailed(let code) where code == 404 {
                AppLogger.debug("ℹ️ Season aggregate credits not found (404) for show \(tmdbID), season \(seasonNumber). Returning empty.", logger: AppLogger.network)
                return []
            }
        }
        inFlightSeasonAggregateCredits[coalescingKey] = task
        return try await task.value
    }

    private static func mapSeasonAggregate(_ d: TMDBAggregateCreditsResponse) -> [SeasonAggregateCastResult] {
        d.cast.compactMap { member in
            guard let id = member.id, let name = member.name, !name.isEmpty else { return nil }
            let character = member.roles.first?.character ?? "Unknown"
            return SeasonAggregateCastResult(
                tmdbPersonID: id,
                name: name,
                characterName: character,
                profileURL: member.profile_path.flatMap { APIClient.tmdbImageURL(path: $0, size: "w185") },
                episodeCount: member.total_episode_count,
                order: member.order
            )
        }
    }

    /// Searches for people, returning all matches in Acting or Directing
    /// (sorted by popularity). Used by the Cast & Crew search picker.
    func searchPeople(query: String) async throws -> [TMDBPersonSearchEntry] {
        return try await executeWithRetry {
            let (data, response) = try await self.dataFromTMDB(path: "/search/person", queryItems: [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "include_adult", value: "false")
            ])
            try self.validateResponse(response)
            let decoded = try self.decoder.decode(TMDBGenericResponse<TMDBPersonSearchEntry>.self, from: data)
            let eligible: Set<String> = ["Acting", "Directing"]
            return decoded.results
                .filter { eligible.contains($0.known_for_department ?? "") }
                .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
        }
    }

    /// Fetches a person's full filmography (combined cast + crew credits).
    func fetchPersonCredits(personID: Int) async throws -> [MediaSearchResult] {
        let (data, response) = try await dataFromTMDB(path: "/person/\(personID)/combined_credits")
        try validateResponse(response)
        let decoded = try decoder.decode(TMDBCombinedCreditsResponse.self, from: data)

        // Deduplicate by TMDB id (a title can appear in both cast and crew,
        // and even multiple times in crew). Prefer the cast / first occurrence.
        var seen = Set<Int>()
        let unique = (decoded.cast + (decoded.crew ?? [])).filter { credit in
            guard let id = credit.id else { return false }
            return seen.insert(id).inserted
        }

        // Sort by TMDB popularity so the filmography shows the most popular titles first.
        let sorted = unique.sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }

        return Self.mapPersonCredits(sorted)
    }

    /// Roles worth showing for crew credits; skips noise like "Thanks"/"Presenter".
    nonisolated private static let keyCrewRoles: Set<String> = [
        "Director", "Writer", "Screenplay", "Producer",
        "Executive Producer", "Creator", "Original Story"
    ]

    /// Maps person credits to MediaSearchResult (movies use `title`/`release_date`,
    /// TV uses `name`/`first_air_date`). Crew credits are limited to key roles.
    nonisolated static func mapPersonCredits(_ credits: [TMDBPersonCredit]) -> [MediaSearchResult] {
        credits.compactMap { credit in
            guard let rawID = credit.id else { return nil }
            let type: MediaType = credit.media_type == "movie" ? .movie : .tvShow
            let displayTitle = (type == .movie ? credit.title : credit.name) ?? credit.title ?? credit.name ?? ""
            guard !displayTitle.isEmpty else { return nil }

            // Cast credits always included; crew only for key roles.
            if let job = credit.job, !keyCrewRoles.contains(job) {
                return nil
            }

            let genres = credit.genre_ids?.compactMap { id in
                type == .movie ? TMDBGenreMap.movieGenres[id] : TMDBGenreMap.tvGenres[id]
            }.prefix(2) ?? []

            let date = type == .movie ? credit.release_date : credit.first_air_date

            return MediaSearchResult(
                id: String(rawID),
                title: displayTitle,
                overview: credit.overview ?? "",
                posterURL: APIClient.tmdbImageURL(path: credit.poster_path),
                releaseDate: date,
                genres: Array(genres),
                type: type,
                originalLanguage: credit.original_language
            )
        }
    }

    // MARK: - Title Logos

    func fetchMovieLogos(tmdbID: Int, originalLanguage: String? = nil, force: Bool = false) async throws -> [String] {
        let resp = try await fetchImagesResponse(path: "/movie/\(tmdbID)/images", cacheKey: "movie_images_\(tmdbID).json", force: force)
        return Self.processLogoURLs(resp.logos, originalLanguage: originalLanguage)
    }

    func fetchTVLogos(tmdbID: Int, originalLanguage: String? = nil, force: Bool = false) async throws -> [String] {
        let resp = try await fetchImagesResponse(path: "/tv/\(tmdbID)/images", cacheKey: "tv_images_\(tmdbID).json", force: force)
        return Self.processLogoURLs(resp.logos, originalLanguage: originalLanguage)
    }

    // MARK: - Poster Options

    func fetchMovieArtwork(
        tmdbID: Int,
        originalLanguage: String? = nil,
        force: Bool = false
    ) async throws -> (logos: [String], posters: [String]) {
        let resp = try await fetchImagesResponse(path: "/movie/\(tmdbID)/images", cacheKey: "movie_images_\(tmdbID).json", force: force)
        return (
            Self.processLogoURLs(resp.logos, originalLanguage: originalLanguage),
            Self.processPosterURLs(resp.posters, originalLanguage: nil)
        )
    }

    func fetchTVArtwork(
        tmdbID: Int,
        originalLanguage: String? = nil,
        force: Bool = false
    ) async throws -> (logos: [String], posters: [String]) {
        let resp = try await fetchImagesResponse(path: "/tv/\(tmdbID)/images", cacheKey: "tv_images_\(tmdbID).json", force: force)
        return (
            Self.processLogoURLs(resp.logos, originalLanguage: originalLanguage),
            Self.processPosterURLs(resp.posters, originalLanguage: nil)
        )
    }

    func fetchMoviePosters(tmdbID: Int, originalLanguage: String? = nil, force: Bool = false) async throws -> [String] {
        let resp = try await fetchImagesResponse(path: "/movie/\(tmdbID)/images", cacheKey: "movie_images_\(tmdbID).json", force: force)
        return Self.processPosterURLs(resp.posters, originalLanguage: nil)
    }

    func fetchTVPosters(tmdbID: Int, originalLanguage: String? = nil, force: Bool = false) async throws -> [String] {
        let resp = try await fetchImagesResponse(path: "/tv/\(tmdbID)/images", cacheKey: "tv_images_\(tmdbID).json", force: force)
        // No language filter. The poster list is a choice, not a translation: a Thai show has no
        // `th` artwork on TMDB and filtering to it left the picker with nothing at all.
        return Self.processPosterURLs(resp.posters, originalLanguage: nil)
    }

    /// Shared pipeline for all `/images` fetches: disk cache → in-flight
    /// coalescing → TMDB fetch. A single request populates both logos and posters.
    private func fetchImagesResponse(
        path: String,
        cacheKey: String,
        force: Bool
    ) async throws -> TMDBImagesResponse {
        let ttl: TimeInterval = force ? -1 : 30 * .secondsInDay

        if !force,
           let cachedData = await getCachedData(forKey: cacheKey, ttl: ttl),
           let decoded = try? decoder.decode(TMDBImagesResponse.self, from: cachedData),
           decoded.posters?.isEmpty != true || decoded.logos?.isEmpty != true {
            return decoded
        }

        if !force, let existing = inFlightImageFetches[cacheKey] {
            return try await existing.value
        }

        let task = Task<TMDBImagesResponse, Error> {
            defer { self.inFlightImageFetches.removeValue(forKey: cacheKey) }
            return try await self.executeWithRetry {
                // Same reason as the providers call: the URL alone carries no Authorization, so a
                // read token produced 401s here and the poster picker saw zero options.
                var request = try self.tmdbRequest(path: path, includeLanguageAndRegion: false)
                if force {
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                }
                let (data, response) = try await self.session.data(for: request)
                try self.validateResponse(response)
                let decoded = try self.decoder.decode(TMDBImagesResponse.self, from: data)
                // Never remember an empty answer: the locale-filter bug cached 52-byte bodies and
                // the picker served them for thirty days.
                if decoded.posters?.isEmpty != true || decoded.logos?.isEmpty != true {
                    self.saveToCache(data: data, forKey: cacheKey)
                }
                return decoded
            }
        }
        inFlightImageFetches[cacheKey] = task
        return try await task.value
    }

    private nonisolated static func processLogoURLs(_ logos: [TMDBLogo]?, originalLanguage: String? = nil) -> [String] {
        guard let logos else { return [] }
        
        // Prioritize: original language > English > null > others
        return logos
            .sorted { a, b in
                let aScore = logoPriority(a, originalLanguage: originalLanguage)
                let bScore = logoPriority(b, originalLanguage: originalLanguage)
                if aScore != bScore { return aScore < bScore }
                return a.width > b.width // Prefer larger logos as tiebreaker
            }
            .compactMap { Self.tmdbImageURL(path: $0.file_path, size: "w780") }
    }
    
    private nonisolated static func logoPriority(_ logo: TMDBLogo, originalLanguage: String?) -> Int {
        let lang = logo.iso_639_1
        if let originalLanguage, lang == originalLanguage { return 0 } // Original language = highest priority
        if lang == "en" { return 1 } // English = second priority
        if lang == nil { return 2 } // No language = third priority
        return 3 // Other languages = lowest priority
    }

    private nonisolated static func processPosterURLs(_ posters: [TMDBPoster]?, originalLanguage: String? = nil) -> [String] {
        guard let posters else { return [] }

        // Prioritize: null language (clean) > original language > English > others, then by vote_average
        return posters
            .sorted { a, b in
                let aScore = posterPriority(a, originalLanguage: originalLanguage)
                let bScore = posterPriority(b, originalLanguage: originalLanguage)
                if aScore != bScore { return aScore < bScore }
                let aVotes = a.vote_average ?? 0
                let bVotes = b.vote_average ?? 0
                return aVotes > bVotes
            }
            .compactMap { Self.tmdbImageURL(path: $0.file_path, size: "w780") }
    }

    private nonisolated static func posterPriority(_ poster: TMDBPoster, originalLanguage: String?) -> Int {
        let lang = poster.iso_639_1
        if lang == nil { return 0 } // No language (clean poster) = highest priority
        if let originalLanguage, lang == originalLanguage { return 1 } // Original language = second priority
        if lang == "en" { return 2 } // English = third priority
        return 3 // Other languages = lowest priority
    }

    // MARK: - OMDb Integration

    func fetchOMDBData(imdbID: String) async -> OMDBFullData? {
        let key = omdbApiKey
        guard !key.isEmpty else { return nil }

        // Check disk cache first
        let cacheKey = "omdb_\(imdbID)"
        if let cachedData = await getCachedData(forKey: cacheKey, ttl: .days30),
           let decoded = try? decoder.decode(OMDBResponse.self, from: cachedData),
           let result = decoded.toFullData {
            return result
        }

        guard var components = URLComponents(string: "https://www.omdbapi.com") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "apikey", value: key),
            URLQueryItem(name: "i", value: imdbID)
        ]
        guard let url = components.url else { return nil }

        return try? await executeWithRetry(maxAttempts: 3) {
            let (data, response) = try await self.session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let decoded = try self.decoder.decode(OMDBResponse.self, from: data)
            if let result = decoded.toFullData {
                self.saveToCache(data: data, forKey: cacheKey)
                return result
            }
            throw URLError(.cannotDecodeContentData)
        }
    }

    // MARK: - TVMaze Integration
    func lookupTVMazeID(tvdbID: Int, force: Bool = false) async throws -> Int? {
        let cacheKey = "tvmaze_tvdb_\(tvdbID)"
        if !force, let cachedData = await getCachedData(forKey: cacheKey, ttl: 30 * .secondsInDay),
           let show = try? decoder.decode(TVMazeShowLookupResponse.self, from: cachedData) {
            return show.id
        }

        return try await executeWithRetry {
            var components = URLComponents(string: "https://api.tvmaze.com/lookup/shows")
            components?.queryItems = [URLQueryItem(name: "thetvdb", value: String(tvdbID))]
            guard let url = components?.url else { throw URLError(.badURL) }
            let (data, response) = try await self.session.data(from: url)
            
            try self.validateResponse(response)
            self.saveToCache(data: data, forKey: cacheKey)
            let show = try self.decoder.decode(TVMazeShowLookupResponse.self, from: data)
            return show.id
        }
    }

    /// Resolves a TVMaze show ID by title, and only when the match can be verified.
    ///
    /// A title search returns every show with a similar name, and Thai GLs collide constantly:
    /// “Us”, “Runaway”, “My Boss” are all the name of an older English or Chinese series. So a
    /// candidate is accepted only when **all three** hold — the title matches exactly once
    /// normalised, the language is the same, and the premiere is within a week of the release date
    /// this app knows. When they do not, the answer is no match at all: no TVMaze id, no airstamp,
    /// no timezone. An empty id is a show with less data; a wrong id is a show with another show's
    /// data, which is worse.
    func lookupTVMazeIDByName(title: String, releaseDate: Date? = nil, language: String? = nil, force: Bool = false) async throws -> Int? {
        let dayKey = releaseDate.map { String(Int($0.timeIntervalSince1970 / 86_400)) } ?? ""
        let langKey = language.map { "_\($0)" } ?? ""
        let cacheKey = "tvmaze_name_\(title.lowercased().replacingOccurrences(of: " ", with: "_"))_\(dayKey)\(langKey)"
        if !force, let cachedData = await getCachedData(forKey: cacheKey, ttl: .secondsInDay),
           let results = try? decoder.decode([TVMazeSearchResult].self, from: cachedData) {
            return Self.bestTVMazeMatch(for: title, releaseDate: releaseDate, language: language, in: results)?.show.id
        }

        return try await executeWithRetry {
            var components = URLComponents(string: "https://api.tvmaze.com/search/shows")
            components?.queryItems = [URLQueryItem(name: "q", value: title)]
            guard let url = components?.url else { throw URLError(.badURL) }
            let (data, response) = try await self.session.data(from: url)
            try self.validateResponse(response)
            let results = try self.decoder.decode([TVMazeSearchResult].self, from: data)
            saveToCache(data: data, forKey: cacheKey)
            return Self.bestTVMazeMatch(for: title, releaseDate: releaseDate, language: language, in: results)?.show.id
        }
    }

    /// Name, language and premiere must all agree. Anything unverifiable is a refusal.
    nonisolated static func bestTVMazeMatch(
        for title: String,
        releaseDate: Date? = nil,
        language: String? = nil,
        in results: [TVMazeSearchResult]
    ) -> TVMazeSearchResult? {
        let target = normalizedShowTitle(title)
        let wantedLanguage = language?.trimmingCharacters(in: .whitespaces).lowercased()

        return results.first { candidate in
            guard normalizedShowTitle(candidate.show.name) == target else { return false }

            guard let wantLang = wantedLanguage, !wantLang.isEmpty,
                  let haveLang = candidate.show.language?.lowercased(),
                  matchesLanguage(tmdbCode: wantLang, tvmazeLanguage: haveLang) else { return false }

            guard let wantDay = releaseDate,
                  let premiered = candidate.show.premiered,
                  let haveDay = Self.utcDay(premiered) else {
                return false
            }
            return Self.daysApart(wantDay, haveDay) <= 7
        }
    }

    /// A `yyyy-MM-dd` date in UTC, or nil when the string is not one.
    nonisolated static func utcDay(_ isoDay: String) -> Date? {
        let parts = String(isoDay.prefix(10)).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Whole days between two instants, ignoring the time of day.
    nonisolated static func daysApart(_ a: Date, _ b: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: a),
            to: calendar.startOfDay(for: b)
        ).day ?? Int.max
        return abs(days)
    }

}

extension APIClient {
    /// Exact name only — no year, no language.
    ///
    /// Kept separate from `bestTVMazeMatch` because a caller that already has the show's own name
    /// (a link from another device, a manual choice) is not guessing: it is confirming.
    nonisolated static func exactTVMazeMatch(for title: String, in results: [TVMazeSearchResult]) -> TVMazeSearchResult? {
        let target = normalizedShowTitle(title)
        return results.first { normalizedShowTitle($0.show.name) == target }
    }

    /// TMDB language codes (`th`) against TVMaze's names (`Thai`).
    nonisolated private static func matchesLanguage(tmdbCode: String, tvmazeLanguage: String) -> Bool {
        let code = tmdbCode.prefix(2).lowercased()
        let lang = tvmazeLanguage.lowercased()
        switch code {
        case "en": return lang == "english"
        case "zh": return lang == "chinese" || lang == "mandarin" || lang == "cantonese"
        case "th": return lang == "thai"
        case "ko": return lang == "korean"
        case "ja": return lang == "japanese"
        case "hi": return lang == "hindi"
        case "te": return lang == "telugu"
        case "ta": return lang == "tamil"
        case "es": return lang == "spanish"
        case "fr": return lang == "french"
        case "de": return lang == "german"
        case "it": return lang == "italian"
        case "pt": return lang == "portuguese"
        default:
            return lang.contains(code)
        }
    }

    nonisolated private static func normalizedShowTitle(_ title: String) -> String {
        title.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func fetchTVMazeSchedule(tvMazeID: Int, force: Bool = false) async throws -> (episode: TVMazeEpisode?, timezone: String?, serviceName: String?, airtime: String?, genres: [String]?, showType: String?) {
        // Check 24h disk cache, unless a forced refresh is asking for the live
        // schedule so a corrected air date can replace a stale cached one.
        let cacheKey = "tvmaze_schedule_\(tvMazeID)"
        if force {
            removeCachedResponse(forKey: cacheKey)
        } else if let cachedData = await getCachedData(forKey: cacheKey, ttl: .secondsInDay),
           let r = try? decoder.decode(TVMazeResponse.self, from: cachedData) {
            return (r._embedded?.nextepisode, r.timezone, r.webChannel?.name ?? r.network?.name, r.schedule?.time, r.genres, r.type)
        }

        return try await executeWithRetry {
            guard let url = URL(string: "https://api.tvmaze.com/shows/\(tvMazeID)?embed=nextepisode") else { throw URLError(.badURL) }
            let (data, response) = try await self.session.data(from: url)
            try self.validateResponse(response)
            let r = try self.decoder.decode(TVMazeResponse.self, from: data)
            saveToCache(data: data, forKey: cacheKey)
            return (r._embedded?.nextepisode, r.timezone, r.webChannel?.name ?? r.network?.name, r.schedule?.time, r.genres, r.type)
        }
    }

    func fetchTVMazeEpisodes(tvMazeID: Int, force: Bool = false) async throws -> [TVMazeEpisode] {
        // Check 24h disk cache. An *empty* answer is not cached: TVMaze adds episodes to a Thai
        // show week by week (and sometimes only after it has aired), so a "no episodes yet" from
        // yesterday must not be served for a day. One extra request per refresh for a show with
        // nothing scheduled is a fair price for the next episode appearing.
        let cacheKey = "tvmaze_episodes_\(tvMazeID)"
        if !force, let cachedData = await getCachedData(forKey: cacheKey, ttl: .secondsInDay),
           let cached = try? decoder.decode([TVMazeEpisode].self, from: cachedData),
           !cached.isEmpty {
            return cached
        }

        return try await executeWithRetry {
            guard let url = URL(string: "https://api.tvmaze.com/shows/\(tvMazeID)/episodes") else { throw URLError(.badURL) }
            let (data, response) = try await self.session.data(from: url)
            try self.validateResponse(response)
            let result = try self.decoder.decode([TVMazeEpisode].self, from: data)
            if !result.isEmpty {
                saveToCache(data: data, forKey: cacheKey)
            }
            return result
        }
    }

    func fetchTrendingMovies() async throws -> [MediaSearchResult] {
        if let cached = trendingMoviesCache, Date().timeIntervalSince(cached.timestamp) < trendingCacheTTL {
            return cached.data
        }
        let (data, response) = try await dataFromTMDB(path: "/trending/movie/day")
        try validateResponse(response)
        let decoded = try decoder.decode(TMDBGenericResponse<TMDBMovie>.self, from: data)
        let results = decoded.results.map { $0.toSearchResult() }
        trendingMoviesCache = (results, Date())
        return results
    }

    func fetchTrendingTVShows() async throws -> [MediaSearchResult] {
        if let cached = trendingTVCache, Date().timeIntervalSince(cached.timestamp) < trendingCacheTTL {
            return cached.data
        }
        let (data, response) = try await dataFromTMDB(path: "/trending/tv/day")
        try validateResponse(response)
        let decoded = try decoder.decode(TMDBGenericResponse<TMDBTV>.self, from: data)
        let results = decoded.results.map { $0.toSearchResult() }
        trendingTVCache = (results, Date())
        return results
    }

    private func executeWithRetry<T: Sendable>(maxAttempts: Int = 5, request: @Sendable () async throws -> T) async throws -> T {
        var attempts = 0
        while attempts < maxAttempts {
            try Task.checkCancellation()
            do {
                return try await request()
            } catch APIError.rateLimited {
                attempts += 1
                if attempts >= maxAttempts { throw APIError.rateLimited }
                let base = pow(2.0, Double(attempts))
                let delay = base * Double.random(in: 0.75...1.25)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                try Task.checkCancellation()
            } catch {
                let shouldRetry: Bool
                if let urlError = error as? URLError {
                    // `.notConnectedToInternet` is deliberately absent: being
                    // offline is not transient, and `waitsForConnectivity` already
                    // resumes the request when the path returns. Retrying it five
                    // times turned every background attempt on a wake without
                    // Wi-Fi into ~half a minute of sleeping work.
                    shouldRetry = urlError.code == .timedOut || urlError.code == .networkConnectionLost || urlError.code == .dnsLookupFailed || urlError.code == .cannotConnectToHost
                } else if let apiError = error as? APIError, case .requestFailed(let code) = apiError {
                    shouldRetry = code >= 500
                } else {
                    shouldRetry = false
                }
                if shouldRetry {
                    attempts += 1
                    if attempts >= maxAttempts { throw error }
                    // A lost path makes the next attempt pointless no matter what
                    // the error said; let the caller (or waitsForConnectivity) retry.
                    if await MainActor.run(body: { !NetworkMonitor.shared.isConnected }) { throw error }
                    let base = pow(2.0, Double(attempts))
                    let delay = base * Double.random(in: 0.75...1.25)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                throw error
            }
        }
        throw APIError.rateLimited
    }
    
    private nonisolated func validateResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if http.statusCode == 429 { throw APIError.rateLimited }
        if !(200...299).contains(http.statusCode) { throw APIError.requestFailed(http.statusCode) }
    }

    // MARK: - Key Validation

    /// Validates a TMDB API key with a lightweight /configuration request.
    func validateTMDBKey(key: String) async -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var components = URLComponents(string: "https://api.themoviedb.org/3/configuration")
        let isBearer = isJWTToken(trimmed)
        if !isBearer {
            components?.queryItems = [URLQueryItem(name: "api_key", value: trimmed)]
        }
        guard let url = components?.url else { return false }
        var request = URLRequest(url: url)
        if isBearer {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (_, response) = try await session.data(for: request)
            try validateResponse(response)
            return true
        } catch {
            return false
        }
    }

    /// Validates an OMDb API key with a lightweight query against the endpoint.
    func validateOMDBKey(key: String) async -> Bool {
        guard !key.isEmpty else { return false }
        var components = URLComponents(string: "https://www.omdbapi.com")
        components?.queryItems = [URLQueryItem(name: "apikey", value: key)]
        guard let url = components?.url else { return false }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return false }
            let decoded = try? decoder.decode(OMDBResponse.self, from: data)
            return decoded?.isSuccess == true
        } catch {
            return false
        }
    }

    // MARK: - TMDB Account & Favorites

    /// Fetches the current TMDB user account ID using the configured token.
    func fetchTMDBAccountID() async throws -> Int {
        let cachedID = PreferenceStore.shared.int(AppPreference.tmdbAccountID)
        if cachedID > 0 {
            return cachedID
        }
        let (data, response) = try await dataFromTMDB(path: "/account")
        try validateResponse(response)
        struct AccountResponse: Codable {
            let id: Int
        }
        let account = try decoder.decode(AccountResponse.self, from: data)
        PreferenceStore.shared.set(account.id, for: AppPreference.tmdbAccountID)
        return account.id
    }

    /// Fetches all favorite items (movies or tv) from TMDB for the user's account across all pages.
    func fetchTMDBFavorites(mediaType: MediaType) async throws -> [MediaSearchResult] {
        let accountID = try await fetchTMDBAccountID()
        let path = mediaType == .movie ? "/account/\(accountID)/favorite/movies" : "/account/\(accountID)/favorite/tv"
        
        var results: [MediaSearchResult] = []
        var currentPage = 1
        var totalPages = 1

        struct PaginatedFavorites<T: Codable & TMDBMedia>: Codable {
            let page: Int
            let total_pages: Int
            let results: [T]
        }

        repeat {
            let queryItems = [URLQueryItem(name: "page", value: "\(currentPage)")]
            let (data, response) = try await dataFromTMDB(path: path, queryItems: queryItems)
            try validateResponse(response)

            if mediaType == .movie {
                let decoded = try decoder.decode(PaginatedFavorites<TMDBMovie>.self, from: data)
                results.append(contentsOf: decoded.results.map { $0.toSearchResult() })
                totalPages = decoded.total_pages
            } else {
                let decoded = try decoder.decode(PaginatedFavorites<TMDBTV>.self, from: data)
                results.append(contentsOf: decoded.results.map { $0.toSearchResult() })
                totalPages = decoded.total_pages
            }
            currentPage += 1
        } while currentPage <= totalPages && currentPage <= 10

        return results
    }

    /// Sets or removes an item as favorite on TMDB.
    func setTMDBFavorite(mediaType: MediaType, tmdbID: Int, favorite: Bool) async throws -> Bool {
        let accountID = try await fetchTMDBAccountID()
        let path = "/account/\(accountID)/favorite"
        var request = try tmdbRequest(path: path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "media_type": mediaType == .movie ? "movie" : "tv",
            "media_id": tmdbID,
            "favorite": favorite
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        try validateResponse(response)
        struct FavoriteResponse: Codable {
            let success: Bool?
            let status_code: Int?
        }
        let res = try? decoder.decode(FavoriteResponse.self, from: data)
        return res?.success == true || res?.status_code == 1 || res?.status_code == 12 || res?.status_code == 13
    }

    // MARK: - TMDB Recommendations

    /// Fetches recommendations from TMDB for a specific movie or TV show.
    func fetchTMDBItemRecommendations(mediaType: MediaType, tmdbID: Int) async throws -> [MediaSearchResult] {
        let path = mediaType == .movie ? "/movie/\(tmdbID)/recommendations" : "/tv/\(tmdbID)/recommendations"
        let (data, response) = try await dataFromTMDB(path: path)
        try validateResponse(response)

        if mediaType == .movie {
            let decoded = try decoder.decode(TMDBGenericResponse<TMDBMovie>.self, from: data)
            return decoded.results.prefix(15).map { $0.toSearchResult() }
        } else {
            let decoded = try decoder.decode(TMDBGenericResponse<TMDBTV>.self, from: data)
            return decoded.results.prefix(15).map { $0.toSearchResult() }
        }
    }
}
