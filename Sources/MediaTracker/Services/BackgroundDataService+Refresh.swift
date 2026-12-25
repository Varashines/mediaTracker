import Foundation
import SwiftData
import AppKit

/// Reconciles one season's TMDB and TVMaze episode data.
/// The union preserves announced episodes that a provider has not listed yet.
/// TVMaze improves generic titles and current air metadata; TMDB remains the
/// runtime authority whenever it has a per-episode value.
enum RuntimeFallback {
    static func reconcile(
        tmdbEpisodes: [TVEpisodeResult],
        tvmazeSeason: [TVMazeEpisode]
    ) -> [TVEpisodeResult] {
        guard !tvmazeSeason.isEmpty else { return tmdbEpisodes }

        let validMazeEpisodes = tvmazeSeason
            .filter { ($0.season ?? 0) > 0 && ($0.number ?? 0) > 0 }
            .sorted { ($0.number ?? 0) < ($1.number ?? 0) }
        guard !validMazeEpisodes.isEmpty else { return tmdbEpisodes }

        let mazeByNumber = Dictionary(
            validMazeEpisodes.map { ($0.number!, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let tmdbNumbers = Set(tmdbEpisodes.map(\.episodeNumber))

        var reconciled = tmdbEpisodes.map { episode in
            guard let mazeEpisode = mazeByNumber[episode.episodeNumber] else {
                return episode
            }

            let mazeName = mazeEpisode.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let shouldUseMazeName = isPlaceholderTitle(episode.name, episodeNumber: episode.episodeNumber)
                && !isPlaceholderTitle(mazeName, episodeNumber: episode.episodeNumber)

            return TVEpisodeResult(
                episodeNumber: episode.episodeNumber,
                name: shouldUseMazeName ? mazeName : episode.name,
                overview: nonEmpty(episode.overview) ?? mazeEpisode.strippedSummary,
                airDate: nonEmpty(mazeEpisode.airdate) ?? episode.airDate,
                runtime: episode.runtime ?? mazeEpisode.runtime
            )
        }

        let extras = validMazeEpisodes
            .filter { !tmdbNumbers.contains($0.number!) }
            .map {
                TVEpisodeResult(
                    episodeNumber: $0.number!,
                    name: $0.name,
                    overview: $0.strippedSummary,
                    airDate: $0.airdate,
                    runtime: $0.runtime
                )
            }
        reconciled.append(contentsOf: extras)
        return reconciled.sorted { $0.episodeNumber < $1.episodeNumber }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func isPlaceholderTitle(_ title: String?, episodeNumber: Int) -> Bool {
        guard let normalized = nonEmpty(title)?.lowercased() else { return true }
        return normalized == "episode \(episodeNumber)"
            || normalized == "ep \(episodeNumber)"
    }

    static func runtimeMap(
        tmdbEpisodes: [TVEpisodeResult],
        tvmazeSeason: [TVMazeEpisode]
    ) -> [Int: Int] {
        Dictionary(
            reconcile(tmdbEpisodes: tmdbEpisodes, tvmazeSeason: tvmazeSeason)
                .compactMap { episode in
                    episode.runtime.map { (episode.episodeNumber, $0) }
                },
            uniquingKeysWith: { first, _ in first }
        )
    }

    static func validExtras(
        tmdbEpisodeNumbers: Set<Int>,
        tvmazeSeason: [TVMazeEpisode]
    ) -> [TVMazeEpisode] {
        tvmazeSeason.filter {
            guard ($0.season ?? 0) > 0, let number = $0.number, number > 0 else { return false }
            return !tmdbEpisodeNumbers.contains(number)
        }
    }
}

extension BackgroundDataService {
    /// The name from TMDB, applied only when the local one is missing or is still the import
    /// placeholder.
    ///
    /// A title's name is supplied at creation and nowhere else, and the cloud import has none to
    /// give — so an imported title was created as "Importing..." and stayed that way. It is also the
    /// string the TVMaze lookup matches on, which means an imported show could never resolve its
    /// episodes either. Only the placeholder is replaced, so a name that is already real is left
    /// alone.
    private func applyFetchedTitle(to item: MediaItem, from fetched: String?) {
        guard let fetched,
              !fetched.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let current = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.isEmpty || current == MediaItem.importPlaceholder else { return }
        item.title = fetched
    }

    func refreshMovie(id: String, tmdbID: Int, force: Bool = false) async -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        guard let item = try? modelContext.fetch(descriptor).first else { return false }
        
        do {
            let details = try await APIClient.shared.fetchMovieDetails(tmdbID: tmdbID, force: force)
            applyFetchedTitle(to: item, from: details.title)
            item.releaseDate = DateUtils.parseDate(details.releaseDate)
            if let newOverview = details.overview {
                item.overview = newOverview
            }
            
            item.posterURL = APIClient.tmdbImageURL(path: details.posterPath) ?? item.posterURL
            item.backdropURL = APIClient.tmdbImageURL(path: details.backdropPath, size: "w1280")
            
            let movieDetails = item.movieDetails ?? MovieDetails(tmdbID: tmdbID)
            movieDetails.item = item
            item.movieDetails = movieDetails
            movieDetails.runtime = details.runtime
            movieDetails.genres = details.genres
            movieDetails.voteAverage = details.voteAverage
            movieDetails.originalLanguage = details.originalLanguage
            movieDetails.creators = details.directors.map { $0.name }
            let directorsWithProfiles = details.directors.compactMap { d -> (name: String, path: String)? in
                guard let path = d.profilePath, !path.isEmpty else { return nil }
                return (d.name, path)
            }
            if !directorsWithProfiles.isEmpty {
                let names = directorsWithProfiles.map { $0.name }
                let existing = FetchDescriptor<PersonImageEntity>(predicate: #Predicate { names.contains($0.name) })
                let knownNames = Set((try? modelContext.fetch(existing))?.map { $0.name } ?? [])
                for director in directorsWithProfiles where !knownNames.contains(director.name) {
                    modelContext.insert(PersonImageEntity(name: director.name, profileURL: APIClient.tmdbImageURL(path: director.path, size: "w185")))
                }
            }
            // Parallelize OMDB + logos + color extraction
            let itemState = item.state
            let itemTaste = item.tasteValue
            let itemLogoURL = item.titleLogoURL
            let itemPosterURL = item.posterURL
            async let omdbTask: OMDBFullData? = {
                if !(itemState == .wishlist && itemTaste == TasteValue.none.rawValue),
                   let imdbID = details.imdbID {
                    return await APIClient.shared.fetchOMDBData(imdbID: imdbID)
                }
                return nil
            }()
            
            async let artworkTask: (logos: [String], posters: [String])? = {
                if itemLogoURL == nil || itemPosterURL == nil {
                    return try? await APIClient.shared.fetchMovieArtwork(
                        tmdbID: tmdbID,
                        originalLanguage: details.originalLanguage,
                        force: force
                    )
                }
                return nil
            }()
            
            if let omdb = await omdbTask {
                movieDetails.rottenTomatoesScore = omdb.rottenTomatoesScore
                movieDetails.imdbRating = omdb.imdbRating
                movieDetails.contentRating = omdb.contentRating
            }
            
            if let artwork = await artworkTask {
                if item.titleLogoURL == nil {
                    item.titleLogoURL = artwork.logos.first
                }
                if item.posterURL == nil {
                    item.posterURL = artwork.posters.first
                }
            }
            
            let prodNames = details.productionCompanies.map { $0.name }
            let prodLogos = details.productionCompanies.map { $0.logoPath ?? "" }
            movieDetails.network = prodNames.isEmpty ? nil : prodNames.joined(separator: ",")
            movieDetails.networkLogoPath = prodLogos.isEmpty ? nil : prodLogos.joined(separator: ",")
            movieDetails.status = details.status
            
            
            let newCastResults = details.cast
            let currentCast = item.displayCast
            // Short-circuit: quick check before expensive sort-and-zip.
            // Normalize the TMDB list the same way syncCastCache builds storedCast
            // (exclude Creator/Director, dedupe by name+character, cap at 30) so the
            // comparison is like-for-like instead of uncapped-vs-capped.
            var seen = Set<String>()
            var normalizedNew: [CastMemberResult] = []
            for c in newCastResults.sorted(by: { $0.order < $1.order }) {
                guard c.character != "Creator", c.character != "Director" else { continue }
                let key = "\(c.name)|\(c.character)"
                guard seen.insert(key).inserted else { continue }
                normalizedNew.append(c)
                if normalizedNew.count >= 15 { break }
            }
            let currentNormalized = currentCast.map { (name: $0.name, character: $0.characterName) }
            let newNormalized = normalizedNew.map { (name: $0.name, character: $0.character) }
            let hasChanged = currentNormalized.count != newNormalized.count ||
                            zip(currentNormalized, newNormalized)
                            .contains(where: { $0.name != $1.name || $0.character != $1.character })

            if hasChanged || movieDetails.cast.isEmpty {
                movieDetails.cast.forEach { modelContext.delete($0) }

                var newCastList: [CastMember] = []
                for c in normalizedNew {
                    let profileURL = APIClient.tmdbImageURL(path: c.profilePath, size: "w185")
                    let member = CastMember(name: c.name, characterName: c.character, profileURL: profileURL, order: c.order, mediaID: item.id)
                    member.movieDetails = movieDetails
                    modelContext.insert(member)
                    newCastList.append(member)
                }
                movieDetails.cast = newCastList
            }
            
            if movieDetails.modelContext == nil { modelContext.insert(movieDetails) }
            item.cachedTrailerKey = details.trailerKey
            item.cachedWatchProviders = details.streamingProviders.map { $0.name }
            item.cachedWatchProviderLogoPaths = details.streamingProviders.map { $0.logoPath ?? "" }
            item.syncCachedProperties(dirty: .all)
            item.lastUpdated = Date()
            return true
        } catch {
            return false
        }
    }

    func refreshTVShow(id: String, tmdbID: Int, metadataOnly: Bool = false, force: Bool = false) async -> Bool {
        let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        guard let item = try? modelContext.fetch(descriptor).first else { return false }

        do {
            let details = try await APIClient.shared.fetchTVDetails(tmdbID: tmdbID, force: force)
            let now = Date()
            let latestReleaseDate = DateUtils.parseDate(details.firstAirDate)
            let isThai = (details.originalLanguage ?? item.cachedLanguage) == "th"
            applyFetchedTitle(to: item, from: details.name)
            let tvDetails = item.tvShowDetails ?? TVShowDetails(tmdbID: tmdbID)
            tvDetails.item = item
            item.tvShowDetails = tvDetails

            if let latestReleaseDate {
                item.releaseDate = latestReleaseDate
            }
            if let newOverview = details.overview {
                item.overview = newOverview
            }

            item.posterURL = APIClient.tmdbImageURL(path: details.posterPath) ?? item.posterURL
            item.backdropURL = APIClient.tmdbImageURL(path: details.backdropPath, size: "w1280")

            // The provider snapshot is resolved once below, after the episode
            // catalog has had a chance to contribute a local fallback.
            let tmdbNext: AiringEpisode? = {
                guard let raw = details.nextEpisodeDate,
                      let date = DateUtils.parseDate(raw) else { return nil }
                return AiringEpisode(
                    date: date,
                    season: details.nextSeasonNumber,
                    number: details.nextEpisodeNumber
                )
            }()
            // Stored before the TVMaze schedule parse below, which needs the studio hint
            // to pick the right drop rule for the next episode.
            tvDetails.productionCompanies = details.productionCompanies
            
            // Parallelize OMDB + logo fetch early alongside TVMaze lookups
            let tvItemState = item.state
            let tvItemTaste = item.tasteValue
            let tvItemLogoURL = item.titleLogoURL
            let tvItemPosterURL = item.posterURL
            async let omdbTask: OMDBFullData? = {
                if !(tvItemState == .wishlist && tvItemTaste == TasteValue.none.rawValue),
                   let imdbID = details.imdbID, !imdbID.isEmpty {
                    return await APIClient.shared.fetchOMDBData(imdbID: imdbID)
                }
                return nil
            }()

            async let tvArtworkTask: (logos: [String], posters: [String])? = {
                if tvItemLogoURL == nil || tvItemPosterURL == nil {
                    return try? await APIClient.shared.fetchTVArtwork(
                        tmdbID: tmdbID,
                        originalLanguage: details.originalLanguage,
                        force: force
                    )
                }
                return nil
            }()

            var tvMazeID = tvDetails.tvMazeID
            // Look up the TVMaze id if unknown, or re-attempt on a forced refresh.
            // A prior failed lookup stores -1 (which would otherwise disable TVMaze
            // episodes/counts for the life of the item), and forced refreshes always
            // re-resolve so a stale-but-positive ID (TVMaze renamed/collided entry,
            // fuzzy name match) can be corrected.
            if tvMazeID == nil || force {
                var resolved: Int?
                if let tvdbID = details.tvdbID {
                    resolved = try? await APIClient.shared.lookupTVMazeID(tvdbID: tvdbID, force: force)
                }
                if resolved == nil {
                    resolved = try? await APIClient.shared.lookupTVMazeIDByName(
                        title: item.title,
                        releaseDate: latestReleaseDate ?? item.releaseDate,
                        language: details.originalLanguage,
                        force: force
                    )
                }
                if let resolved {
                    tvMazeID = resolved
                    tvDetails.tvMazeID = resolved
                } else if tvDetails.tvMazeID == nil {
                    // Remember the failure for non-forced refreshes; never downgrade
                    // a previously resolved ID just because re-resolution failed.
                    tvDetails.tvMazeID = -1
                }
            }
            
            var mazeEpisodes: [TVMazeEpisode] = []
            var mazeGenres: [String]?
            var tvmazeNext: AiringEpisode?
            if let mID = tvMazeID, mID > 0 {
                async let scheduleTask = try? APIClient.shared.fetchTVMazeSchedule(tvMazeID: mID, force: force)
                async let episodesTask = try? APIClient.shared.fetchTVMazeEpisodes(tvMazeID: mID, force: force)

                let (scheduleResult, fetchedEpisodes) = await (scheduleTask, episodesTask)
                if let (episode, timezone, service, airtime, genres, showType) = scheduleResult {
                    tvDetails.timezone = timezone
                    tvDetails.nextEpisodeTime = airtime
                    mazeGenres = genres
                    tvDetails.showType = showType

                    if let schedule = episode,
                       (schedule.season ?? 1) > 0,
                       let date = DateUtils.parseEpisodeDate(
                           schedule.airdate,
                           time: schedule.airtime,
                           airstamp: schedule.airstamp,
                           timezone: timezone,
                           serviceName: service,
                           for: tvDetails
                       ) {
                        tvmazeNext = AiringEpisode(
                            date: date,
                            season: schedule.season,
                            number: schedule.number
                        )
                    }
                }

                mazeEpisodes = fetchedEpisodes ?? []
            }

            let mazeDict: [String: TVMazeEpisode] = {
                var dict: [String: TVMazeEpisode] = [:]
                dict.reserveCapacity(mazeEpisodes.count)
                for ep in mazeEpisodes {
                    if let s = ep.season, let n = ep.number {
                        dict["\(s)_\(n)"] = ep
                    }
                }
                return dict
            }()

            // Pre-compute TVMaze episodes grouped by season (Sendable, so it can
            // be captured safely by the concurrent task group).
            let mazeEpisodesBySeason: [Int: [TVEpisodeResult]] = {
                var bySeason: [Int: [TVEpisodeResult]] = [:]
                for ep in mazeEpisodes {
                    guard let s = ep.season, let n = ep.number else { continue }
                    bySeason[s, default: []].append(
                        TVEpisodeResult(
                            episodeNumber: n,
                            name: ep.name,
                            overview: ep.strippedSummary,
                            airDate: ep.airdate,
                            runtime: ep.runtime
                        )
                    )
                }
                for (s, eps) in bySeason {
                    bySeason[s] = eps.sorted { $0.episodeNumber < $1.episodeNumber }
                }
                return bySeason
            }()

            // Raw TVMaze episodes grouped by season for season-level reconciliation.
            let mazeRawBySeason = TVMazeEpisode.rawBySeason(mazeEpisodes)

            let newCastResults = details.cast
            // Compare like with like. The stored relationship is capped at 15 and
            // drops Creator/Director rows, while TMDB returns up to 30 raw credits —
            // comparing counts directly made every show with more than 15 credits
            // look changed. Each refresh then deleted and re-inserted 15 CastMember
            // rows (dirtying the context) and cleared the taste/scoped caches even
            // when the cast was identical.
            let normalizedNewCast = Self.normalizedCast(from: newCastResults, limit: 15)
            let currentCast = tvDetails.cast
                .filter { $0.characterName != "Creator" && $0.characterName != "Director" }
                .sorted { $0.order < $1.order }
                .prefix(15)
            let hasChanged = currentCast.count != normalizedNewCast.count ||
                zip(currentCast, normalizedNewCast).contains { current, new in
                    current.name != new.name
                        || current.characterName != new.character
                        || current.profileURL != new.profileURL
                }

            if hasChanged || tvDetails.cast.isEmpty {
                tvDetails.cast.forEach { modelContext.delete($0) }

                var newCastList: [CastMember] = []
                for c in normalizedNewCast {
                    let member = CastMember(name: c.name, characterName: c.character, profileURL: c.profileURL, order: c.order, mediaID: item.id)
                    member.tvShowDetails = tvDetails
                    modelContext.insert(member)
                    newCastList.append(member)
                }
                tvDetails.cast = newCastList
            }

            if tvDetails.modelContext == nil { modelContext.insert(tvDetails) }
            tvDetails.item = item
            tvDetails.status = details.status
            tvDetails.originalLanguage = details.originalLanguage
            tvDetails.voteAverage = details.voteAverage
            tvDetails.network = details.network
            tvDetails.networkLogoPath = details.networkLogoPath

            // Thai shows: the count comes from TVMaze.
            //
            // TMDB's `number_of_episodes` for a Thai series is regularly short — it lists the
            // episodes it has titles for, and those are often a subset of what has aired (and are
            // usually named "Episode 7" until someone types the real title in). TVMaze schedules
            // these shows episode by episode, so its list is the one that matches what aired.
            //
            // Only the count is taken from it. Seasons and runtimes stay TMDB's, because TVMaze
            // numbers specials as season 0 and the app's season rows are TMDB's.
            let mazeAiredEpisodes = mazeEpisodes.filter { ($0.season ?? 0) > 0 }
            let mazeSeasonCount = Set(mazeAiredEpisodes.compactMap { $0.season }).count
            tvDetails.numberOfSeasons = (isThai && mazeSeasonCount > 0)
                ? mazeSeasonCount
                : details.numberOfSeasons
            tvDetails.numberOfEpisodes = (isThai && !mazeAiredEpisodes.isEmpty)
                ? mazeAiredEpisodes.count
                : details.numberOfEpisodes

            // Merge TMDB + TVMaze genres for richer coverage
            var mergedGenres = Set(details.genres)
            if let mazeGenres {
                for genre in mazeGenres { mergedGenres.insert(genre) }
            }
            tvDetails.genres = Array(mergedGenres)

            tvDetails.creators = details.creators.map { $0.name }
            let creatorsWithProfiles = details.creators.compactMap { c -> (name: String, path: String)? in
                guard let path = c.profilePath, !path.isEmpty else { return nil }
                return (c.name, path)
            }
            if !creatorsWithProfiles.isEmpty {
                let names = creatorsWithProfiles.map { $0.name }
                let existing = FetchDescriptor<PersonImageEntity>(predicate: #Predicate { names.contains($0.name) })
                let knownNames = Set((try? modelContext.fetch(existing))?.map { $0.name } ?? [])
                for creator in creatorsWithProfiles where !knownNames.contains(creator.name) {
                    modelContext.insert(PersonImageEntity(name: creator.name, profileURL: APIClient.tmdbImageURL(path: creator.path, size: "w185")))
                }
            }

            if let omdb = await omdbTask {
                tvDetails.imdbRating = omdb.imdbRating
                tvDetails.contentRating = omdb.contentRating
                tvDetails.rottenTomatoesScore = omdb.rottenTomatoesScore
            }

            if let artwork = await tvArtworkTask {
                if item.titleLogoURL == nil {
                    item.titleLogoURL = artwork.logos.first
                }
                if item.posterURL == nil {
                    item.posterURL = artwork.posters.first
                }
            }

            if !metadataOnly {
                // Prefetch existing seasons before the task group so cast fetches
                // can skip seasons that already have cast rows (force still refetches).
                let existingSeasonsDesc = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.showID == tmdbID })
                let existingSeasons = (try? modelContext.fetch(existingSeasonsDesc)) ?? []
                var seasonByID: [String: TVSeason] = [:]
                var seasonHasCast: [Int: Bool] = [:]
                for s in existingSeasons {
                    if let uid = s.uniqueID { seasonByID[uid] = s }
                    seasonHasCast[s.seasonNumber] = s.seasonCastCount > 0
                }

                // Only the newest (and any not-yet-stored) season can have changed
                // between weekly refreshes. A forced refresh still takes everything.
                let seasonsToSync = SeasonRefreshScope.seasonsToFetch(
                    from: details.seasons,
                    existingSeasonNumbers: Set(existingSeasons.map(\.seasonNumber)),
                    force: force
                )

                struct FetchedSeasonData {
                    let seasonNumber: Int
                    let name: String?
                    let episodeCount: Int
                    let airDate: String?
                    let episodes: [TVEpisodeResult]
                    /// TMDB per-episode runtimes keyed by episode number. TVMaze is
                    /// the episode-list authority, but runtime comes only from TMDB
                    /// (nil when TMDB has no runtime for an episode).
                    let tmdbRuntimes: [Int: Int]
                    let seasonCast: [SeasonAggregateCastResult]
                    /// False when cast was skipped because the season already has rows
                    /// and this is not a force refresh — skip merge so empty [] can't wipe.
                    let didFetchCast: Bool
                    /// True when both episode sources were fetched successfully, so
                    /// an unwatched row absent from their reconciled union is stale.
                    let shouldPruneStaleEpisodes: Bool
                }

                var fetchedSeasons: [FetchedSeasonData] = []

                var didWriteSeasonCast = false

                let maxConcurrentSeasonTasks = 6
                var activeTaskCount = 0

                fetchedSeasons = await withTaskGroup(of: FetchedSeasonData?.self) { group in
                    var collected: [FetchedSeasonData] = []
                    for seasonData in seasonsToSync {
                        let sNum = seasonData.season_number
                        let needsCastFetch = force || !(seasonHasCast[sNum] ?? false)

                        if activeTaskCount >= maxConcurrentSeasonTasks {
                            if let finished = await group.next() {
                                if let finished { collected.append(finished) }
                            }
                            activeTaskCount -= 1
                        }

                        activeTaskCount += 1
                        group.addTask {
                            // Skip aggregate credits when the season already has cast
                            // rows and this is not a force refresh (healer covers gaps).
                            let credits: [SeasonAggregateCastResult]
                            if needsCastFetch {
                                credits = (try? await APIClient.shared.fetchSeasonAggregateCredits(tmdbID: tmdbID, seasonNumber: sNum, force: force)) ?? []
                            } else {
                                credits = []
                            }

                            // Preserve announced TMDB episodes while enriching matching,
                            // already-published rows with TVMaze data. TVMaze can lag
                            // behind the announced season total for currently airing shows.
                            let usesTVMaze = !(mazeEpisodesBySeason[sNum]?.isEmpty ?? true)
                            let episodes: [TVEpisodeResult]
                            let tmdbEpisodes: [TVEpisodeResult]
                            let fetchedTMDBEpisodes: Bool
                            if let mazeSeasonEps = mazeEpisodesBySeason[sNum], !mazeSeasonEps.isEmpty {
                                do {
                                    tmdbEpisodes = try await APIClient.shared.fetchSeasonDetails(tmdbID: tmdbID, seasonNumber: sNum, force: force)
                                    fetchedTMDBEpisodes = true
                                } catch {
                                    AppLogger.warning("⚠️ Failed to fetch TMDB season \(sNum) for show \(tmdbID); preserving existing rows.", logger: AppLogger.background)
                                    tmdbEpisodes = []
                                    fetchedTMDBEpisodes = false
                                }
                                // Thai shows take TVMaze's list as the list.
                                //
                                // `RuntimeFallback.reconcile` is a union, which keeps TMDB's
                                // announced-but-unaired episodes — right for a Western show whose
                                // schedule TMDB tracks first, wrong for a Thai one, where TMDB is
                                // routinely ahead by two episodes and the season header then reads
                                // "10 EPISODES" for a show that has aired eight. TMDB still supplies
                                // the runtimes below.
                                episodes = isThai
                                    ? mazeSeasonEps
                                    : RuntimeFallback.reconcile(
                                        tmdbEpisodes: tmdbEpisodes,
                                        tvmazeSeason: mazeRawBySeason[sNum] ?? []
                                    )
                            } else {
                                do {
                                    tmdbEpisodes = try await APIClient.shared.fetchSeasonDetails(tmdbID: tmdbID, seasonNumber: sNum, force: force)
                                    fetchedTMDBEpisodes = true
                                    episodes = tmdbEpisodes
                                } catch {
                                    AppLogger.warning("⚠️ Failed to fetch season \(sNum) for show \(tmdbID): \(AppLogger.redactedError(error))", logger: AppLogger.background)
                                    return nil
                                }
                            }

                            // TMDB leads; TVMaze fills missing runtimes for matching
                            // episode numbers without allowing a series-wide mismatch to
                            // overwrite otherwise valid season data.
                            let tvmazeRawForSeason = mazeRawBySeason[sNum] ?? []
                            let tmdbRuntimes = RuntimeFallback.runtimeMap(
                                tmdbEpisodes: tmdbEpisodes,
                                tvmazeSeason: tvmazeRawForSeason
                            )
                            // The count for a Thai show is TVMaze's, unless TVMaze has nothing for
                            // the season — then TMDB's is the only answer there is.
                            let tvMazeCount = mazeEpisodesBySeason[sNum]?.count ?? 0
                            let authoritativeCount = (isThai && tvMazeCount > 0)
                                ? tvMazeCount
                                : episodes.count
                            if isThai && tvMazeCount == 0 {
                                AppLogger.warning(
                                    "TVMaze has no episodes for \(tmdbID) season \(sNum); using TMDB's \(episodes.count)",
                                    logger: AppLogger.background
                                )
                            }
                            return FetchedSeasonData(
                                seasonNumber: sNum,
                                name: seasonData.name,
                                episodeCount: authoritativeCount,
                                airDate: seasonData.air_date,
                                episodes: episodes,
                                tmdbRuntimes: tmdbRuntimes,
                                seasonCast: credits,
                                didFetchCast: needsCastFetch,
                                shouldPruneStaleEpisodes: usesTVMaze && fetchedTMDBEpisodes
                            )
                        }
                    }
                    for await result in group {
                        if let result { collected.append(result) }
                    }
                    return collected.sorted { $0.seasonNumber < $1.seasonNumber }
                }

                let existingEpisodesDesc = FetchDescriptor<TVEpisode>(predicate: #Predicate { $0.showID == tmdbID })
                let existingEpisodes = (try? modelContext.fetch(existingEpisodesDesc)) ?? []
                var episodeByID: [String: TVEpisode] = [:]
                var episodesBySeason: [Int: [String: TVEpisode]] = [:]
                for e in existingEpisodes {
                    if let uid = e.uniqueID {
                        episodeByID[uid] = e
                        episodesBySeason[e.seasonNumber, default: [:]][uid] = e
                    }
                }

                for seasonData in fetchedSeasons {
                    let sNum = seasonData.seasonNumber
                    let seasonUniqueID = "\(tmdbID)_\(sNum)"

                    let season = seasonByID[seasonUniqueID] ?? TVSeason(seasonNumber: sNum, name: seasonData.name ?? "Season \(sNum)", episodeCount: seasonData.episodeCount, airDate: seasonData.airDate, showID: tmdbID)
                    season.showID = tmdbID
                    season.episodeCount = seasonData.episodeCount

                    let resolvedSeasonAirDate: String? = {
                        let brief = seasonData.airDate?.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let brief, !brief.isEmpty { return brief }
                        return ShowDateReconciliation.earliestDayString(seasonData.episodes.map(\.airDate))
                    }()
                    if let resolvedSeasonAirDate, season.airDate != resolvedSeasonAirDate {
                        season.airDate = resolvedSeasonAirDate
                    }

                    if season.modelContext == nil {
                        modelContext.insert(season)
                    }
                    if season.tvShowDetails?.persistentModelID != tvDetails.persistentModelID {
                        season.tvShowDetails = tvDetails
                    }

                    for ep in seasonData.episodes {
                        let epUniqueID = "\(tmdbID)_\(sNum)_\(ep.episodeNumber)"
                        let epName = ep.name ?? "Episode \(ep.episodeNumber)"
                        let epOverview = ep.overview ?? ""

                        let matchingMaze = mazeDict["\(sNum)_\(ep.episodeNumber)"]
                        let runtime = seasonData.tmdbRuntimes[ep.episodeNumber]

                        let episode = episodeByID[epUniqueID] ?? TVEpisode(episodeNumber: ep.episodeNumber, seasonNumber: sNum, name: epName, overview: epOverview, airDate: ep.airDate, airstamp: matchingMaze?.airstamp, runtime: runtime, showID: tmdbID)
                        episode.showID = tmdbID

                        if episode.modelContext == nil {
                            episode.season = season
                            modelContext.insert(episode)
                            episode.updateAirDateValue()
                        } else {
                            if episode.season?.persistentModelID != season.persistentModelID {
                                episode.season = season
                            }
                            // Assign only what actually differs. Writing the same value
                            // still marks the row dirty in SwiftData, so the previous
                            // unconditional rewrite dirtied every episode of every
                            // refreshed show and made the next save write all of them
                            // back. A narrower `propertiesToFetch` cannot help here:
                            // these rows are read for the comparison and written on
                            // change, and an unfetched property would fault per row.
                            if episode.name != epName { episode.name = epName }
                            if episode.overview != epOverview { episode.overview = epOverview }
                            if episode.airDate != ep.airDate { episode.airDate = ep.airDate }
                            if episode.airstamp != matchingMaze?.airstamp { episode.airstamp = matchingMaze?.airstamp }
                            if episode.runtime != runtime { episode.runtime = runtime }
                            episode.updateAirDateValue()
                        }
                    }

                    // Delete only episodes absent from both successfully fetched
                    // sources. This avoids removing TMDB-announced future episodes
                    // merely because TVMaze has not published them yet.
                    if seasonData.shouldPruneStaleEpisodes {
                        let validIDs = Set(seasonData.episodes.map { "\(tmdbID)_\(sNum)_\($0.episodeNumber)" })
                        if let seasonEpisodes = episodesBySeason[sNum] {
                            for (uid, ep) in seasonEpisodes where !validIDs.contains(uid) {
                                // Never discard a viewing. A row the new list no longer carries
                                // may still be the only record that someone watched it — the
                                // list is a schedule, and schedules get renumbered.
                                if ep.isWatched { continue }
                                if ep.modelContext != nil { modelContext.delete(ep) }
                            }
                        }
                    }

                    // Persist per-season aggregate credits (only when fetched —
                    // a skipped [] must not wipe existing cast rows).
                    if seasonData.didFetchCast,
                       mergeSeasonCast(seasonData.seasonCast, into: season, tmdbID: tmdbID) {
                        didWriteSeasonCast = true
                    }
                }

                // Prune seasons absent from the authoritative TMDB season list.
                // This must use the provider's list, not `fetchedSeasons`: a season
                // skipped by the refresh scope (or whose fetch failed) is not gone.
                let authoritativeSeasonNumbers = Set(details.seasons.map(\.season_number))
                if !authoritativeSeasonNumbers.isEmpty {
                    for existingSeason in existingSeasons {
                        if !authoritativeSeasonNumbers.contains(existingSeason.seasonNumber) {
                            // Delete all episodes attached to this orphaned season first — unless one
                            // of them was watched, in which case the season stays: history is not
                            // something a refresh gets to delete.
                            if existingSeason.episodes.liveModels.contains(where: { $0.isWatched }) { continue }
                            for ep in existingSeason.episodes.liveModels {
                                if ep.modelContext != nil { modelContext.delete(ep) }
                            }
                            if existingSeason.modelContext != nil { modelContext.delete(existingSeason) }
                        }
                    }
                }

                tvDetails.recalculateCachedProperties(triggerSync: true, force: true)
                if didWriteSeasonCast {
                    await MainActor.run { TasteActor.clearCache() }
                    ScopedStatsActor.invalidateCache()
                }
            }

            // TMDB's season briefs are authoritative for season air dates. Update
            // existing rows even when metadataOnly skips the episode crawl; this is
            // what heals a season still carrying an older premiere date.
            if !details.seasons.isEmpty {
                let seasonBriefDesc = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.showID == tmdbID })
                if let existingSeasons = try? modelContext.fetch(seasonBriefDesc) {
                    var seasonByNumber: [Int: TVSeason] = [:]
                    for season in existingSeasons { seasonByNumber[season.seasonNumber] = season }
                    for brief in details.seasons {
                        guard let season = seasonByNumber[brief.season_number] else { continue }
                        let briefDate = brief.air_date?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let resolvedDate = (briefDate?.isEmpty == false) ? briefDate : season.earliestEpisodeAirDateString
                        if let resolvedDate, season.airDate != resolvedDate {
                            season.airDate = resolvedDate
                        }
                    }
                }
            }

            // One next-episode snapshot for both metadata-only and full refreshes.
            // A past provider date is rejected; the local catalog fills the gap.
            let localNext = tvDetails.futureAiringEpisode(now: now)
            let resolvedNext = ShowDateReconciliation.resolveNextEpisode(
                tmdb: tmdbNext,
                tvmaze: tvmazeNext,
                local: localNext,
                preferTVMaze: isThai,
                now: now
            )
            tvDetails.nextEpisodeDate = resolvedNext?.date
            tvDetails.nextSeasonNumber = resolvedNext?.season
            tvDetails.nextEpisodeNumber = resolvedNext?.number
            if item.releaseDate == nil {
                item.releaseDate = tvDetails.seriesPremiereEpisodeDate
            }

            item.cachedWatchProviders = details.streamingProviders.map { $0.name }
            item.cachedWatchProviderLogoPaths = details.streamingProviders.map { $0.logoPath ?? "" }
            if let trailer = details.trailerKey {
                item.cachedTrailerKey = trailer
            }
            await extractAndSavePosterColor(for: item)
            item.syncCachedProperties(dirty: .all)
            item.lastUpdated = Date()
            return true
        } catch {
            return false
        }
    }


    /// On-demand fetch of a single season's aggregate credits, persisting
    /// SeasonCastMember rows and invalidating taste caches. Used when a user
    /// requests "This season" cast for a show that hasn't been synced yet.
    func refreshSeasonCast(tmdbID: Int, seasonNumber: Int, save: Bool = true) async {
        guard let cast = try? await APIClient.shared.fetchSeasonAggregateCredits(tmdbID: tmdbID, seasonNumber: seasonNumber) else { return }

        let seasonUniqueID = "\(tmdbID)_\(seasonNumber)"
        guard let season = (try? modelContext.fetch(FetchDescriptor<TVSeason>(predicate: #Predicate { $0.uniqueID == seasonUniqueID })))?.first else { return }

        _ = mergeSeasonCast(cast, into: season, tmdbID: tmdbID)

        if save {
            modelContext.saveReportingFailure()
        }
        await MainActor.run { TasteActor.clearCache() }
        ScopedStatsActor.invalidateCache()
    }

    /// Upserts an aggregate-cast list into a season: updates field-by-field,
    /// inserts missing members, and deletes rows absent from the incoming list.
    /// Caps persisted members to top 12 billed to prevent database & memory bloat.
    /// Returns true when any row was inserted or deleted.
    @discardableResult
    private func mergeSeasonCast(_ cast: [SeasonAggregateCastResult], into season: TVSeason, tmdbID: Int) -> Bool {
        var didWrite = false
        let seasonNumber = season.seasonNumber

        // Keep top 12 billing actors sorted by order ascending
        let cappedCast = Array(cast.sorted { $0.order < $1.order }.prefix(12))

        var existingByID: [String: SeasonCastMember] = [:]
        for c in season.seasonCast.liveModels {
            if let uid = c.uniqueID { existingByID[uid] = c }
        }
        var seenIDs = Set<String>()
        var insertedCount = 0
        for cr in cappedCast {
            let uid = "\(tmdbID)_\(seasonNumber)_\(cr.tmdbPersonID)"
            seenIDs.insert(uid)
            let member = existingByID[uid]
                ?? SeasonCastMember(seasonNumber: seasonNumber, tmdbPersonID: cr.tmdbPersonID, name: cr.name, characterName: cr.characterName, profileURL: cr.profileURL, episodeCount: cr.episodeCount, order: cr.order, showID: tmdbID)
            member.name = cr.name
            member.characterName = cr.characterName
            member.profileURL = cr.profileURL
            member.episodeCount = cr.episodeCount
            member.order = cr.order
            member.seasonNumber = seasonNumber
            if member.modelContext == nil {
                member.season = season
                modelContext.insert(member)
                insertedCount += 1
                didWrite = true
            } else if member.season?.persistentModelID != season.persistentModelID {
                member.season = season
            }
        }
        var deletedCount = 0
        for (uid, member) in existingByID where !seenIDs.contains(uid) {
            modelContext.delete(member)
            deletedCount += 1
            didWrite = true
        }
        // Keep the denormalized counter in sync so relationship-free scans stay accurate.
        season.seasonCastCount = max(0, existingByID.count + insertedCount - deletedCount)
        return didWrite
    }


    func extractAndSavePosterColor(for item: MediaItem, deferIfHeavy: Bool = false, save: Bool = false) async {
        let effectivePoster = item.effectivePosterURL
        let shouldExtract = item.themeColorHex == nil || item.themeColorSourceURL != effectivePoster
        guard shouldExtract,
              let poster = effectivePoster else { return }

        // If deferIfHeavy is true and thermal/power state is throttled, skip synchronous extraction.
        if deferIfHeavy && isThermalThrottled {
            return
        }

        // Use the shared download/downsample/decode path so poster-color work
        // cannot bypass the image-cache concurrency and memory bounds.
        guard let cached = await ImageCache.shared.get(forKey: poster, targetSize: .thumbSmall) else { return }
        let image = cached.image

        let palette = await ColorExtractor.extractThemePalette(from: image)
        item.themeColorHex = palette.primary.toHex()
        item.themeSecondaryColorHex = palette.secondary.toHex()
        item.themeMutedColorHex = palette.muted.toHex()
        item.themeColorSourceURL = poster

        // Opt-in, and off by default. This runs *inside* a metadata refresh, and a save mid-flow
        // invalidates the objects the rest of that refresh is still holding — the crash was a
        // `CastMember` read trapping three lines after this returned, because the context it came
        // from had been reset underneath it. The detail's own path passes `save: true`, where it is
        // the last thing that happens rather than a step in the middle.
        if save { modelContext.saveReportingFailure() }
    }

    /// Extracts one item's poster colour, by id, in this service's own context.
    ///
    /// The detail opens on the main context and cannot hand that item to a background one, so it
    /// asks for the work by id — the same shape `refreshSingleItem` already uses. The extraction
    /// itself is unchanged: the detail simply had no way to ask for it, so a title whose detail had
    /// been opened still had no stored colour.
    func extractPosterColor(id: String) async {
        guard let item = (try? modelContext.fetch(
            FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })
        ))?.first else { return }
        // Terminal here: nothing else in this call touches the context afterwards.
        await extractAndSavePosterColor(for: item, save: true)
    }

    /// Fills in poster colours for titles that have none.
    ///
    /// Deliberately separate from the metadata refresh: this needs no TMDB call, only the poster
    /// image and the palette, so it is cheap enough to run over a small batch on every pass. It is
    /// what lets a title added after the colour backfill catch up on its own rather than waiting
    /// for its detail to be opened — and it is not a migration, so it keeps running as titles
    /// arrive instead of running once and leaving a gap behind it.
    @discardableResult
    func backfillPosterColors(limit: Int = 10) async -> Int {
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.themeColorHex == nil },
            sortBy: [SortDescriptor(\MediaItem.lastInteractionDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        guard let items = try? modelContext.fetch(descriptor), !items.isEmpty else { return 0 }

        var written = 0
        for item in items {
            await extractAndSavePosterColor(for: item)
            if item.themeColorHex != nil { written += 1 }
        }

        // One save at the end. This pass owns the context for its whole life, so this is terminal
        // rather than a step in the middle of something else — which is what made the mid-refresh
        // save crash.
        if written > 0 { modelContext.saveReportingFailure() }
        return written
    }

    /// TMDB credits normalized exactly the way they are persisted: Creator/Director
    /// rows dropped, duplicates collapsed on `name|character`, ordered by credit
    /// order, and capped at `limit`. Used for both the change comparison and the
    /// insert pass so the two can never drift apart again.
    private static func normalizedCast(
        from results: [CastMemberResult],
        limit: Int
    ) -> [(name: String, character: String, profileURL: String?, order: Int)] {
        var seen = Set<String>()
        var normalized: [(name: String, character: String, profileURL: String?, order: Int)] = []
        normalized.reserveCapacity(min(results.count, limit))
        for credit in results.sorted(by: { $0.order < $1.order }) {
            guard credit.character != "Creator", credit.character != "Director" else { continue }
            let key = "\(credit.name)|\(credit.character)"
            guard seen.insert(key).inserted else { continue }
            normalized.append((
                name: credit.name,
                character: credit.character,
                profileURL: APIClient.tmdbImageURL(path: credit.profilePath, size: "w185"),
                order: credit.order
            ))
            if normalized.count >= limit { break }
        }
        return normalized
    }
}
