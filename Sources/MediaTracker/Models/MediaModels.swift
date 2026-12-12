import Foundation
import SwiftData

// MARK: - Movie Details (Database Model)

@Model
final class MovieDetails {
    var tmdbID: Int
    var runtime: Int?
    var genres: [String] = []
    var voteAverage: Double?
    var rottenTomatoesScore: Int?
    var imdbRating: Double?
    var contentRating: String?
    var originalLanguage: String?
    var creators: [String] = []
    var status: String?
    @Relationship(deleteRule: .cascade, inverse: \CastMember.movieDetails) var cast: [CastMember] = []
    var network: String?
    var networkLogoPath: String?
    var item: MediaItem?

    init(tmdbID: Int) {
        self.tmdbID = tmdbID
    }
}

// MARK: - Movie Models (API Structures)

struct TMDBMovie: TMDBMedia {
    let id: Int
    let title: String
    let overview: String
    let poster_path: String?
    let backdrop_path: String?
    let release_date: String?
    let genre_ids: [Int]?
    let original_language: String?
    
    var displayTitle: String { title }
    var releaseDateString: String? { release_date }
    var mediaType: MediaType { .movie }
}

struct TMDBProductionCompany: Codable {
    let id: Int
    let name: String
    let logo_path: String?
    let origin_country: String?
}

struct TMDBMovieDetailsResponse: Codable {
    let runtime: Int?, genres: [TMDBGenre], vote_average: Double?, release_date: String?, backdrop_path: String?, poster_path: String?
    let overview: String?
    /// The name. It was in every response all along and simply was not decoded, which is why a
    /// title imported from the cloud could never be renamed from TMDB — see
    /// `BackgroundDataService.applyFetchedTitle`.
    let title: String?
    let original_language: String?
    let status: String?
    let credits: TMDBCreditsResponse?
    let release_dates: TMDBReleaseDatesResponse?
    let production_companies: [TMDBProductionCompany]?
    let external_ids: TMDBExternalIDs?
    let videos: TMDBVideoResponse?
    let watch_providers: TMDBWatchProvidersResponse?

    enum CodingKeys: String, CodingKey {
        case runtime, genres, vote_average, release_date, backdrop_path, poster_path, title
        case overview, original_language, status, credits, release_dates, production_companies, external_ids, videos
        case watch_providers = "watch/providers"
    }
}

struct OMDBFullData: Sendable {
    let rottenTomatoesScore: Int?
    let imdbRating: Double?
    let contentRating: String?
}

struct OMDBResponse: Codable {
    let response: String?
    let ratings: [OMDBRating]?
    let imdbRating: String?
    let rated: String?
    
    struct OMDBRating: Codable {
        let source: String
        let value: String
        
        enum CodingKeys: String, CodingKey {
            case source = "Source"
            case value = "Value"
        }
    }
    
    enum CodingKeys: String, CodingKey {
        case response = "Response"
        case ratings = "Ratings"
        case imdbRating
        case rated = "Rated"
    }
    
    var isSuccess: Bool { response == "True" }
    
    var toFullData: OMDBFullData? {
        guard isSuccess else { return nil }
        let rtScore = ratings?.first(where: { $0.source == "Rotten Tomatoes" })
            .map { $0.value.trimmingCharacters(in: CharacterSet(charactersIn: "%")) }
            .flatMap(Int.init)
        let imdb = imdbRating.flatMap(Double.init)
        return OMDBFullData(rottenTomatoesScore: rtScore, imdbRating: imdb, contentRating: rated)
    }
}

struct TMDBReleaseDatesResponse: Codable {
    let results: [TMDBRegionalReleaseDates]
}

struct TMDBRegionalReleaseDates: Codable {
    let iso_3166_1: String
    let release_dates: [TMDBReleaseDateDetail]
}

struct TMDBReleaseDateDetail: Codable {
    let release_date: String
    let type: Int // 3 is Theatrical
}

// MARK: - TV Models (API Structures)

struct TMDBTV: TMDBMedia {
    let id: Int
    let name: String
    let overview: String
    let poster_path: String?
    let backdrop_path: String?
    let first_air_date: String?
    let genre_ids: [Int]?
    let original_language: String?
    
    var displayTitle: String { name }
    var releaseDateString: String? { first_air_date }
    var mediaType: MediaType { .tvShow }
}

struct TMDBTVDetailsResponse: Codable {
    let number_of_seasons: Int?
    let number_of_episodes: Int?
    let status: String?
    let vote_average: Double?
    let genres: [TMDBGenre]?
    let backdrop_path: String?
    let poster_path: String?
    let overview: String?
    /// The name, for the same reason as `TMDBMovieDetailsResponse.title`.
    let name: String?
    let original_language: String?
    let networks: [TMDBNetwork]?
    let production_companies: [TMDBProductionCompany]?
    let created_by: [TMDBPerson]?
    let seasons: [TMDBSeasonBrief]?
    let first_air_date: String?
    let next_episode_to_air: TMDBNextEpisode?
    let external_ids: TMDBExternalIDs?
    let credits: TMDBCreditsResponse?
    let aggregate_credits: TMDBAggregateCreditsResponse?
    let videos: TMDBVideoResponse?
    let watch_providers: TMDBWatchProvidersResponse?

    enum CodingKeys: String, CodingKey {
        case number_of_seasons, number_of_episodes, status, vote_average, genres, backdrop_path, poster_path
        case overview, name, original_language, networks, production_companies, created_by, seasons, first_air_date, next_episode_to_air, external_ids, credits, aggregate_credits, videos
        case watch_providers = "watch/providers"
    }
}

// MARK: - TV Season (Database Model)

@Model
final class TVSeason {
    var seasonNumber: Int
    var name: String
    var episodeCount: Int
    var airDate: String?
    var showID: Int?
    @Attribute(.unique) var uniqueID: String?
    var tvShowDetails: TVShowDetails?
    @Relationship(deleteRule: .cascade, inverse: \TVEpisode.season) var episodes: [TVEpisode] = []
    /// Per-season cast credits (aggregate credits). Cascade-deleted with the season.
    @Relationship(deleteRule: .cascade, inverse: \SeasonCastMember.season) var seasonCast: [SeasonCastMember] = []
    /// Denormalized count of `seasonCast` rows, maintained by `mergeSeasonCast`.
    /// Lets background scans (e.g. missing-cast backfill) filter with a plain
    /// predicate instead of faulting the relationship for every season row.
    var seasonCastCount: Int = 0

    /// Per-season taste override. nil = inherit the show's overall taste.
    /// Stored as a raw string so enums-as-raw-strings convention applies.
    var tasteOverrideRaw: String?

    /// Denormalized counts for O(1) UI performance
    var watchedEpisodesCount: Int = 0
    var totalEpisodesCount: Int = 0

    /// Convenience: the season's effective taste (override, or nil when it inherits the show).
    var tasteOverride: TasteValue? {
        get { tasteOverrideRaw.flatMap(TasteValue.init(rawValue:)) }
        set { tasteOverrideRaw = newValue?.rawValue }
    }

    /// Whether every episode in the season has been watched. Used to decide
    /// whether the season inherits the show's overall taste.
    var isFullyWatched: Bool {
        let total = max(totalEpisodesCount, episodeCount)
        return total > 0 && watchedEpisodesCount >= total
    }

    /// Earliest provider air-date string in the season, falling back to a UTC
    /// `yyyy-MM-dd` rendering of the stored date value. Used to heal a season's
    /// air date from its episode rows.
    var earliestEpisodeAirDateString: String? {
        let strings = episodes.liveModels.compactMap { episode -> String? in
            guard let raw = episode.airDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }
        if let earliest = strings.min() { return earliest }

        guard let earliest = episodes.liveModels.compactMap(\.airDateValue).min() else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: earliest)
    }


    init(seasonNumber: Int, name: String, episodeCount: Int, airDate: String? = nil, showID: Int? = nil) {
        self.seasonNumber = seasonNumber
        self.name = name
        self.episodeCount = episodeCount
        self.airDate = airDate
        self.showID = showID
        if let showID = showID { self.uniqueID = "\(showID)_\(seasonNumber)" }
    }
}
