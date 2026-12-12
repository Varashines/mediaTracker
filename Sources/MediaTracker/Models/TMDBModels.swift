import Foundation

// MARK: - TMDB Base Protocol
protocol TMDBMedia: Codable {
    var id: Int { get }
    var overview: String { get }
    var poster_path: String? { get }
    var backdrop_path: String? { get }
    var genre_ids: [Int]? { get }
    var displayTitle: String { get }
    var releaseDateString: String? { get }
    var mediaType: MediaType { get }
}

extension TMDBMedia {
    var backdrop_path: String? { nil } // Default implementation
    
    func toSearchResult() -> MediaSearchResult {
        let genreList = genre_ids?.compactMap { id in
            mediaType == .movie ? TMDBGenreMap.movieGenres[id] : TMDBGenreMap.tvGenres[id]
        }.prefix(2) ?? []
        
        var languageCode: String? = nil
        if let movie = self as? TMDBMovie {
            languageCode = movie.original_language
        } else if let tv = self as? TMDBTV {
            languageCode = tv.original_language
        }

        return MediaSearchResult(
            id: String(id),
            title: displayTitle,
            overview: overview,
            posterURL: APIClient.tmdbImageURL(path: poster_path),
            releaseDate: releaseDateString,
            genres: Array(genreList),
            type: mediaType,
            originalLanguage: languageCode
        )
    }
}

struct TMDBGenericResponse<T: Codable>: Codable {
    let results: [T]
}

// MARK: - Genre Mappings
struct TMDBGenreMap {
    static let movieGenres: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime", 
        99: "Documentary", 18: "Drama", 10751: "Family", 14: "Fantasy", 36: "History", 
        27: "Horror", 10402: "Music", 9648: "Mystery", 10749: "Romance", 878: "Sci-Fi", 
        10770: "TV Movie", 53: "Thriller", 10752: "War", 37: "Western"
    ]
    static let tvGenres: [Int: String] = [
        10759: "Action & Adventure", 16: "Animation", 35: "Comedy", 80: "Crime", 
        99: "Documentary", 18: "Drama", 10751: "Family", 10762: "Kids", 9648: "Mystery", 
        10763: "News", 10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap", 
        10767: "Talk", 10768: "War & Politics", 37: "Western"
    ]
}

struct TMDBGenre: Codable { let name: String }

struct TMDBNetwork: Codable {
    let name: String?
    let logo_path: String?
}

struct TMDBPerson: Codable {
    let name: String?
    let profile_path: String?
}

struct TMDBPersonSearchEntry: Codable {
    let id: Int?
    let name: String?
    let profile_path: String?
    let popularity: Double?
    let known_for_department: String?
    let known_for: [TMDBPersonCredit]?
}

struct TMDBPersonCredit: Codable {
    let id: Int?
    let title: String?
    let name: String?
    let media_type: String?
    let poster_path: String?
    let overview: String?
    let genre_ids: [Int]?
    let release_date: String?
    let first_air_date: String?
    let character: String?
    let original_language: String?
    let job: String?
    let popularity: Double?
}

struct TMDBCombinedCreditsResponse: Codable {
    let cast: [TMDBPersonCredit]
    let crew: [TMDBPersonCredit]?
}

struct TMDBExternalIDs: Codable {
    let tvdb_id: Int?
    let imdb_id: String?
}
struct TMDBNextEpisode: Codable { let air_date: String?, episode_number: Int?, season_number: Int? }
struct TMDBSeasonBrief: Codable { let season_number: Int, name: String?, episode_count: Int, air_date: String? }
struct TMDBSeasonResponse: Codable { let episodes: [TMDBEpisodeBrief] }
struct TMDBEpisodeBrief: Codable { let episode_number: Int, name: String?, overview: String?, air_date: String?, runtime: Int? }

/// Full episode payload from `/tv/{id}/season/{n}/episode/{e}`. Season lists
/// only return the brief fields, so the still image is fetched on demand when
/// an episode is shared rather than stored on `TVEpisode`.
struct TMDBEpisodeDetails: Codable, Sendable {
    let episode_number: Int?
    let season_number: Int?
    let name: String?
    let overview: String?
    let air_date: String?
    let runtime: Int?
    let still_path: String?
    let vote_average: Double?
}

struct TMDBCreditsResponse: Codable {
    let cast: [TMDBMovieCastMember]
    let crew: [TMDBMovieCrewMember]?
}

struct TMDBMovieCrewMember: Codable {
    let name: String?
    let job: String?
    let profile_path: String?
}

struct TMDBMovieCastMember: Codable {
    let name: String?
    let character: String?
    let profile_path: String?
    let order: Int
}

struct TMDBAggregateCreditsResponse: Codable {
    let cast: [TMDBAggregateCastMember]
    let crew: [TMDBMovieCrewMember]?
}

/// Result model for per-season aggregate credits.
struct SeasonAggregateCastResult: Sendable {
    let tmdbPersonID: Int
    let name: String
    let characterName: String
    let profileURL: String?
    let episodeCount: Int
    let order: Int
}

struct TMDBAggregateCastMember: Codable {
    let id: Int?
    let name: String?
    let roles: [TMDBRole]
    let profile_path: String?
    let order: Int
    let total_episode_count: Int
}

struct TMDBRole: Codable {
    let character: String?
    let episode_count: Int
}

// MARK: - Video/Trailer
struct TMDBVideoResponse: Codable {
    let results: [TMDBVideo]?
}
struct TMDBVideo: Codable {
    let key: String
    let site: String
    let type: String
    let official: Bool?
}

// MARK: - Title Logos
struct TMDBImagesResponse: Codable {
    let logos: [TMDBLogo]?
    let posters: [TMDBPoster]?
}

struct TMDBLogo: Codable {
    let file_path: String
    let iso_639_1: String?
    let width: Int
    let height: Int
}

struct TMDBPoster: Codable {
    let file_path: String
    let iso_639_1: String?
    let width: Int
    let height: Int
    let vote_average: Double?
    let vote_count: Int?
}

// MARK: - Watch Providers
struct TMDBWatchProvidersResponse: Codable {
    let results: [String: TMDBWatchRegion]?
}

struct TMDBWatchRegion: Codable {
    let flatrate: [TMDBWatchProvider]?
    let free: [TMDBWatchProvider]?
    let ads: [TMDBWatchProvider]?
    let link: String?
}

struct TMDBWatchProvider: Codable {
    let provider_id: Int
    let provider_name: String
    let logo_path: String?
}
