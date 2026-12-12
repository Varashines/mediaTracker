import Foundation

enum UserDefaultsKeys: String {
    // API Keys
    case tmdbAPIKey = "tmdb_api_key"
    case omdbAPIKey = "omdb_api_key"
    case mmAPIKey = "mm_api_key"
    case mmDebugMode = "mm_debug_mode"
    
    // System
    case hapticsEnabled = "haptics_enabled"
    case audioEnabled = "audio_enabled"
    case preventSleepMode = "prevent_sleep_mode"
    case skipStartupTasks = "skip_startup_background_tasks"
    case autoMarkEpisodesWatched = "auto_mark_episodes_watched"
    case appLockEnabled = "app_lock_enabled"
    
    // Appearance
    case themePreference = "theme_preference"
    case themePreset = "theme_preset"
    case backgroundIntensity = "background_intensity"
    case useTitleLogos = "use_title_logos"
    case reduceVisualEffects = "reduce_visual_effects"
    
    // Notifications
    case notificationsEnabled = "notifications_enabled"
    case notificationsMovies = "notifications_movies"
    case notificationsTV = "notifications_tv"
    case notificationsTime = "notifications_time"
    case weeklyDigestEnabled = "weekly_digest_enabled"
    case weeklyDigestWeekday = "weekly_digest_weekday"
    case weeklyDigestTime = "weekly_digest_time"
    
    // Discovery
    case hiddenStudios = "hidden_studios"
    case studioAliases = "studio_aliases"
    case discoveryAutoSync = "discovery_auto_sync"
    
    // Collections
    case pinnedSystemCategories = "pinned_system_categories"
    
    // Search
    case recentSearches = "recent_searches"
    
    // Migrations
    case genreDeconstructionV1 = "genre_deconstruction_v1"
    case searchableLanguageV1 = "searchable_language_v1"
    case colorExtractionVersion = "colorExtractionVersion"
    case watchHistoryBackfillV1 = "watch_history_backfill_v1"
    case watchHistoryRepairV1 = "watch_history_repair_v1"
    case watchHistoryDedupV1 = "watch_history_dedup_v1"
    case importedMovieEventRepairV1 = "imported_movie_event_repair_v1"
    case tasteCanonicalizationV1 = "taste_canonicalization_v1"
    case collectionDedupeV1 = "collection_dedupe_v1"
    
    // Taste weights
    case tasteWeightGenre = "taste_weight_genre"
    case tasteWeightCreator = "taste_weight_creator"
    case tasteWeightCast = "taste_weight_cast"
    case tasteWeightNetwork = "taste_weight_network"
    case tasteWeightLang = "taste_weight_lang"
    case cachedForYouPicks = "cached_for_you_picks"
    case tasteVersion = "taste_version"
    
    // Spotlight
    case spotlightSearchQuery = "spotlight_search_query"
    case spotlightOpenID = "spotlight_open_id"
    
    // Recommendations & TMDB Sync
    case recommendationSource = "recommendation_source"
    case syncTMDBFavorites = "sync_tmdb_favorites"
    case tmdbAccountID = "tmdb_account_id"

    // Cloud Sync (Supabase)
    case cloudSyncEnabled = "cloud_sync_enabled"
    case cloudSyncURL = "cloud_sync_url"
    case cloudSyncAnonKey = "cloud_sync_anon_key"
    case cloudSyncKey = "cloud_sync_key"
    case cloudSyncLastTimestamp = "cloud_sync_last_timestamp"
    /// Incremental pull watermark: the newest server `updated_at` the last sync saw.
    case cloudSyncWatermark = "cloud_sync_watermark"
}
