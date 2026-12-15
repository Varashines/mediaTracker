import Foundation
import SwiftData

struct CacheDirtyFlags: OptionSet, Sendable {
    let rawValue: Int
    static let progress   = CacheDirtyFlags(rawValue: 1 << 0)
    static let badge      = CacheDirtyFlags(rawValue: 1 << 1)
    static let metadata   = CacheDirtyFlags(rawValue: 1 << 2)
    static let cast       = CacheDirtyFlags(rawValue: 1 << 3)
    static let searchable = CacheDirtyFlags(rawValue: 1 << 4)
    static let all: CacheDirtyFlags = [.progress, .badge, .metadata, .cast, .searchable]
}

@Model
final class MediaItem: Identifiable {
    #Index<MediaItem>([
        \.stateValue,
        \.isSoftDeleted,
        \.typeValue,
        \.storedIsUpcoming,
        \.tasteValue,
        \.storedSmartBadgeLabel
    ])

    @Attribute(.unique)
    var id: String
    var title: String
    var overview: String
    var posterURL: String?
    var customPosterURL: String?
    var customLogoURL: String?
    var mood: String?
    var backdropURL: String?
    var releaseDate: Date?
    var typeValue: String = "Movie"
    var stateValue: String = "Wishlist"
    var tasteValue: String = "None"
    var themeColorHex: String?
    var themeColorSourceURL: String?
    /// Secondary accent + muted wash from the poster palette (premium detail view).
    var themeSecondaryColorHex: String?
    var themeMutedColorHex: String?
    var lastInteractionDate: Date?
    var lastStateChangeDate: Date?
    /// Earliest date this title was ever watched. Durable across rewatches —
    /// `lastStateChangeDate` moves forward on every rewatch, this does not.
    /// Per-occurrence history lives in `WatchEvent`.
    var firstWatchedAt: Date?
    /// Number of rewatch cycles started for this title. Denormalized from
    /// `WatchCycle` so surfaces can show a rewatch count without a fetch.
    var rewatchCount: Int = 0
    var dateAdded: Date?
    var lastUpdated: Date?
    var isSoftDeleted: Bool = false
    var softDeletedAt: Date?

    /// The name a title created from a cloud row starts with.
    ///
    /// A cloud row carries an id and a tracking state, not a name, so an import has nothing to call
    /// the title until the metadata refresh comes back — and until now nothing wrote that name back
    /// either, so an imported title stayed "Importing..." for good. See
    /// `BackgroundDataService.applyFetchedTitle`.
    static let importPlaceholder = "Importing..."
    
    // Cached values for filtering/grid
    var cachedGenres: [String] = []
    var cachedCreators: [String] = []
    var cachedLanguage: String?
    var cachedNetwork: String?
    var cachedNetworkLogoPath: String?
    var cachedWatchProviders: [String] = []
    var cachedWatchProviderLogoPaths: [String]?
    var cachedNextAiringDate: Date?
    var cachedRuntime: Int?
    var cachedEpisodeRuntime: Int?
    var cachedWatchedEpisodeCount: Int?
    var remainingEpisodesCount: Int?
    /// Number of seasons for a TV show. O(1) lookup for taste weight tiers.
    var cachedSeasonCount: Int = 0

    var storedSmartBadgeLabel: String?
    var storedSmartBadgeIsSparkle: Bool = false
    var storedIsUpcoming: Bool = false
    var storedNextEpisodeLabel: String?
    /// Actual runtime of the next episode to watch (per-episode value, not a
    /// series average). Set/cleared alongside `storedNextEpisodeLabel`.
    var storedNextEpisodeRuntime: Int?
    var storedWatchProgressLabel: String?
    var storedProgress: Double?
    var searchableText: String = ""
    var storedCast: [SimpleCastMember] = []
    var cachedTrailerKey: String?
    var titleLogoURL: String?
    
    var collections: [MediaCollection] = []

    var displayCast: [SimpleCastMember] {
        return storedCast
    }

    init(id: String, title: String, overview: String, posterURL: String? = nil, backdropURL: String? = nil, releaseDate: Date? = nil, type: MediaType? = .movie) {
        self.id = id
        self.title = title
        self.overview = overview
        self.posterURL = posterURL
        self.backdropURL = backdropURL
        self.releaseDate = releaseDate
        self.typeValue = type?.rawValue ?? "Movie"
        let now = Date()
        self.lastInteractionDate = now
        self.lastStateChangeDate = now
        self.dateAdded = now
    }

    /// Hot-path commit: fields must already be mutated. Derived recompute,
    /// disk save, and observation broadcast run off the current frame so a
    /// tap never waits on badge/searchable/save work.
    @MainActor
    func commitChange(dirty: CacheDirtyFlags = .all) {
        let context = modelContext
        let storeContainer = context?.container
        let pid = persistentModelID
        Task { @MainActor [weak self, weak context] in
            guard let storeContainer else { return }
            defer { withExtendedLifetime(storeContainer) {} }
            if let self, self.modelContext != nil {
                self.syncCachedProperties(dirty: dirty)
            }
            if let context {
                SaveCoordinator.shared.requestSave(context)
            }
            MediaStateService.shared.postMediaStateChanged(itemID: pid)
        }
    }

    /// Sync variant for background/batch callers that need derived caches
    /// updated before the next await (imports, migrations, heal passes).
    @MainActor
    func commitChangeNow(dirty: CacheDirtyFlags = .all) {
        syncCachedProperties(dirty: dirty)
        if let context = modelContext {
            SaveCoordinator.shared.requestSave(context)
        }
        MediaStateService.shared.postMediaStateChanged(itemID: persistentModelID)
    }

    var type: MediaType? {
        get { MediaType(rawValue: typeValue) }
        set { typeValue = newValue?.rawValue ?? "Movie" }
    }

    var taste: TasteValue? {
        // Falls back to the tolerant parse so rows carrying a legacy spelling (see
        // `TasteValue.init(stored:)`) still read as a taste instead of nil.
        get { TasteValue(rawValue: tasteValue) ?? TasteValue(stored: tasteValue) }
        set {
            let old = tasteValue
            tasteValue = newValue?.rawValue ?? "None"
            if old != tasteValue {
                lastInteractionDate = Date()
                // Taste is not an input to badge or searchable text — skip both.
                // Setter is nonisolated; capture for MainActor hop like markLoadedEpisodesAsWatched.
                nonisolated(unsafe) let item = self
                nonisolated(unsafe) let context = modelContext
                let pid = persistentModelID
                // Container captured on purpose — see the `state` setter. The
                // `modelContext != nil` guard below does not detect a
                // deallocated ModelContainer, so without this the task outlives
                // the store and traps inside SwiftData.
                let storeContainer = context?.container
                Task { @MainActor in
                    guard let storeContainer else { return }
                    defer { withExtendedLifetime(storeContainer) {} }
                    guard item.modelContext != nil, let context else { return }
                    item.syncCachedProperties(dirty: [])
                    SaveCoordinator.shared.requestSave(context)
                    MediaStateService.shared.postMediaStateChanged(itemID: pid)
                }
            }
        }
    }
    
    var state: MediaState? {
        get { MediaState(rawValue: stateValue) }
        set {
            let old = stateValue
            let previousStateChangeDate = lastStateChangeDate
            stateValue = newValue?.rawValue ?? "Wishlist"
            if old != stateValue {
        let oldState = MediaState(rawValue: old)
        let newState = newValue ?? .wishlist
        lastInteractionDate = Date()
        lastStateChangeDate = Date()
        if newState == .completed { recordFirstWatchIfNeeded(lastStateChangeDate) }

                if typeValue == "TV Show" {
                    BadgeEngine.invalidateScan(for: persistentModelID)
                }

                if typeValue == "TV Show" && stateValue == "Completed" {
                    if PreferenceStore.shared.bool(AppPreference.autoMarkEpisodesWatched) {
                        markLoadedEpisodesAsWatched()
                        if let container = modelContext?.container {
                            let rawID = id
                            Task.detached(priority: .userInitiated) {
                                let progressService = EpisodeProgressService.shared(modelContainer: container)
                                await progressService.markAllEpisodesWatched(itemID: rawID)
                            }
                        }
                    }
                }

                // Defer derived recompute + save + broadcast off the state-change frame.
                // Setter is nonisolated; capture for MainActor hop.
                nonisolated(unsafe) let item = self
                nonisolated(unsafe) let context = modelContext
                if let context {
                    WatchHistoryCoordinator.handleStateChange(
                        item: item,
                        from: oldState,
                        to: newState,
                        context: context,
                        legacyCompletedAt: previousStateChangeDate
                    )
                }
                let pid = persistentModelID
                // The container is captured on purpose. A `ModelContext` does not
                // keep its `ModelContainer` alive, so this deferred work can
                // outlive a deallocated store — the guard below checks
                // `modelContext != nil`, which stays true after the container is
                // gone, and the task then traps inside SwiftData. Holding the
                // container for the task's lifetime makes the store outlive the
                // work that touches it.
                let storeContainer = context?.container
                Task { @MainActor in
                    guard let storeContainer else { return }
                    defer { withExtendedLifetime(storeContainer) {} }
                    guard item.modelContext != nil, let context else { return }
                    item.syncCachedProperties(dirty: [.badge, .searchable])
                    SaveCoordinator.shared.requestSave(context)
                    MediaStateService.shared.postMediaStateChanged(itemID: pid)
                }
            }
        }
    }

    /// Applies a state that came from another device.
    ///
    /// Updates the projection and the watch ledger (so rewatch cycles and
    /// `rewatchCount` move) but never broadcasts or schedules a save: the sync pass
    /// owns persistence, and posting here would echo the change back as a local edit.
    func applyRemoteState(_ newState: MediaState, at date: Date?) {
        let oldValue = stateValue
        let newValue = newState.rawValue
        guard oldValue != newValue else { return }

        let oldState = MediaState(rawValue: oldValue)
        stateValue = newValue
        if let date {
            lastStateChangeDate = date
            if newState == .completed { recordFirstWatchIfNeeded(date) }
        }

        if typeValue == "TV Show" {
            BadgeEngine.invalidateScan(for: persistentModelID)
        }

        guard let context = modelContext else { return }
        WatchHistoryCoordinator.handleStateChange(
            item: self,
            from: oldState,
            to: newState,
            context: context,
            now: date ?? Date(),
            source: .remote
        )
    }

    func applyAutomaticState(_ newState: MediaState, now: Date = Date()) {
        let oldValue = stateValue
        let newValue = newState.rawValue
        guard oldValue != newValue else { return }

        let oldState = MediaState(rawValue: oldValue)
        stateValue = newValue
        lastInteractionDate = now
        lastStateChangeDate = now
        if newState == .completed { recordFirstWatchIfNeeded(now) }

        if typeValue == "TV Show" {
            BadgeEngine.invalidateScan(for: persistentModelID)
        }

        nonisolated(unsafe) let item = self
        nonisolated(unsafe) let context = modelContext
        // Hold the container for the task's lifetime, exactly as the `state` setter
        // does above. A ModelContext does not keep its ModelContainer alive, and
        // `modelContext != nil` stays true after the container is gone, so a deferred
        // save would otherwise trap inside SwiftData.
        let storeContainer = context?.container
        if let context {
            WatchHistoryCoordinator.handleStateChange(
                item: item,
                from: oldState,
                to: newState,
                context: context,
                now: now,
                source: .automatic
            )
        }
        let pid = persistentModelID
        Task { @MainActor in
            guard let storeContainer else { return }
            defer { withExtendedLifetime(storeContainer) {} }
            guard item.modelContext != nil, let context else { return }
            SaveCoordinator.shared.requestSave(context)
            MediaStateService.shared.postMediaStateChanged(itemID: pid)
        }
    }

    /// Records the earliest watch date for the title. Never moves an existing
    /// date backwards unless `date` predates it (e.g. a restored backup).
    func recordFirstWatchIfNeeded(_ date: Date?) {
        guard let date else { return }
        if let existing = firstWatchedAt {
            if date < existing { firstWatchedAt = date }
        } else {
            firstWatchedAt = date
        }
    }

    func markLoadedEpisodesAsWatched() {
        guard type == .tvShow, let details = tvShowDetails else { return }
        // Specials (season 0) are not part of "watched this show". They used to be
        // swept in here, which is how a bulk mark left hundreds of specials marked
        // watched across the library.
        let liveSeasons = details.seasons.liveModels.filter { $0.seasonNumber > 0 }
        let now = Date()
        var mutatedEpisodes: [TVEpisode] = []

        for season in liveSeasons {
            let liveEpisodes = season.episodes.liveModels
            // Only what has actually aired: marking future episodes watched hides them from
            // the release calendar and writes watch history for episodes nobody could watch.
            for episode in liveEpisodes where !episode.isWatched && episode.isAvailable(asOf: now) {
                episode.markWatched(true, recordHistory: false)
                mutatedEpisodes.append(episode)
            }
        }

        let mediaID = self.id
        let mutations = mutatedEpisodes.map { ep in
            let epID = ep.uniqueID ?? "\(mediaID)_\(ep.seasonNumber)_\(ep.episodeNumber)"
            return (episodeID: epID, watchedAt: now, runtimeMinutes: ep.runtime, isWatched: true)
        }

        details.recalculateCachedProperties(triggerSync: true)
        nonisolated(unsafe) let ctx = modelContext
        // Same container pin as `applyAutomaticState` / `commitChange`.
        let storeContainer = ctx?.container
        Task { @MainActor in
            guard let storeContainer else { return }
            defer { withExtendedLifetime(storeContainer) {} }
            if let ctx {
                if !mutations.isEmpty {
                    WatchHistoryCoordinator.batchRecordEpisodeMutations(
                        mediaID: mediaID,
                        mutations: mutations,
                        context: ctx
                    )
                }
                SaveCoordinator.shared.requestSave(ctx)
            }
        }
    }

    @MainActor
    func applyTasteChange(_ newTaste: TasteValue) {
        let didChange = tasteValue != newTaste.rawValue
        if didChange {
            tasteValue = newTaste.rawValue
            lastInteractionDate = Date()
            // Taste is not an input to badge/searchable — skip both.
            // postTasteChanged (cache clears) also runs off this frame.
            // Weak context so deferred Task can't outlive the container.
            let context = modelContext
            let pid = persistentModelID
            Task { @MainActor [weak self, weak context] in
                guard let self, self.modelContext != nil, let context else { return }
                self.syncCachedProperties(dirty: [])
                SaveCoordinator.shared.requestSave(context)
                MediaStateService.shared.postMediaStateChanged(itemID: pid)
                MediaStateService.shared.postTasteChanged()
            }
        }
    }

    @MainActor
    func softDelete(now: Date = Date()) {
        guard !isSoftDeleted else { return }
        isSoftDeleted = true
        softDeletedAt = now
        lastInteractionDate = now
        commitChange(dirty: [.badge])
    }

    @MainActor
    func restoreFromSoftDelete() {
        guard isSoftDeleted else { return }
        isSoftDeleted = false
        softDeletedAt = nil
        lastInteractionDate = Date()
        commitChange(dirty: [.badge])
    }

    @Relationship(deleteRule: .cascade, inverse: \MovieDetails.item) var movieDetails: MovieDetails?
    @Relationship(deleteRule: .cascade, inverse: \TVShowDetails.item) var tvShowDetails: TVShowDetails?
    
    static func availableStates(for type: MediaType, progress: Double?) -> [MediaState] {
        let progressVal = progress ?? 0
        if progressVal >= 1.0 {
            return [.completed, .rewatching]
        } else if progressVal > 0 {
            return [.active, .onHold, .dropped, .rewatching, .completed]
        }
        // Wishlist is the default for 0 progress
        return MediaState.allCases
    }
}

extension MediaItem {
    var isUpcoming: Bool {
        storedIsUpcoming
    }

    var badgeText: String? {
        guard isUpcoming, let date = cachedNextAiringDate else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    var gridBadgeText: String? { badgeText }

    var detailBadgeText: String? {
        guard isUpcoming, let date = cachedNextAiringDate else { return nil }
        if type == .tvShow {
            return date.formatted(date: .abbreviated, time: .shortened)
        } else {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
    }

    var requiresMaintenanceRefresh: Bool {
        guard let last = lastUpdated else { return true }
        return Date().timeIntervalSince(last) > .days30
    }
}

extension MediaItem {
    /// The custom poster the user actually chose, or nil.
    ///
    /// `customPosterURL` carries three states because sync needs them apart: `nil` = this device
    /// has no opinion (the row's poster key is omitted from a push), `""` = the user reset the
    /// poster to the network artwork and that reset has to reach other devices, and a URL = the
    /// chosen artwork. Everything that *displays* a poster wants the last two collapsed, which is
    /// what this does — so `""` never reaches an image loader.
    var effectiveCustomPosterURL: String? {
        guard let customPosterURL, !customPosterURL.isEmpty else { return nil }
        return customPosterURL
    }

    var effectivePosterURL: String? {
        effectiveCustomPosterURL ?? posterURL
    }

    var effectiveLogoURL: String? {
        effectiveCustomLogoURL ?? titleLogoURL
    }

    /// Same three-state convention as the poster: `nil` = no local opinion,
    /// `""` = explicitly reset, a URL = the chosen artwork. Readers fold the
    /// reset back to the network logo so `""` never reaches an image loader.
    var effectiveCustomLogoURL: String? {
        guard let customLogoURL, !customLogoURL.isEmpty else { return nil }
        return customLogoURL
    }

    /// Scalar columns needed to render a thumbnail. Deliberately excludes
    /// `searchableText`: that column is a multi-KB lowercased blob read only by
    /// `#Predicate` (SQL-side), so listing it made every thumbnail fetch — including
    /// 2,000-row refinement scans — carry text the result path never touches.
    nonisolated(unsafe) static let thumbnailProperties: [PartialKeyPath<MediaItem>] = [
        \.id, \.title, \.posterURL, \.customPosterURL, \.backdropURL, \.releaseDate,
        \.typeValue, \.stateValue, \.tasteValue, \.themeColorHex, \.themeColorSourceURL,
        \.lastInteractionDate, \.lastStateChangeDate, \.dateAdded, \.lastUpdated,
        \.mood, \.isSoftDeleted, \.softDeletedAt,
        \.cachedGenres, \.cachedCreators, \.cachedLanguage, \.cachedNetwork,
        \.cachedNetworkLogoPath, \.cachedWatchProviders, \.cachedWatchProviderLogoPaths, \.cachedNextAiringDate, \.cachedRuntime,
        \.cachedEpisodeRuntime, \.cachedWatchedEpisodeCount, \.remainingEpisodesCount,
        \.cachedSeasonCount,
        \.storedSmartBadgeLabel, \.storedSmartBadgeIsSparkle, \.storedIsUpcoming,
        \.storedNextEpisodeLabel, \.storedNextEpisodeRuntime, \.storedWatchProgressLabel, \.storedProgress,
        \.cachedTrailerKey, \.titleLogoURL, \.customLogoURL,
    ]

    nonisolated(unsafe) static let thumbnailPropertiesWithCast: [PartialKeyPath<MediaItem>] = thumbnailProperties + [\.storedCast]

    /// Fields used to evaluate Swift-level filters without materializing every
    /// display-only column for the whole candidate set.
    nonisolated(unsafe) static let refinementProperties: [PartialKeyPath<MediaItem>] = [
        \.id, \.title, \.typeValue, \.stateValue, \.tasteValue, \.isSoftDeleted,
        \.releaseDate, \.cachedGenres, \.cachedLanguage, \.cachedNetwork,
        \.cachedWatchProviders, \.cachedRuntime, \.cachedEpisodeRuntime,
        \.cachedNextAiringDate, \.storedSmartBadgeLabel, \.storedIsUpcoming,
        \.storedProgress
    ]

    /// Search scoring adds creators/cast. Overview is intentionally omitted:
    /// overview-only matches are ineligible, and a direct match returns before
    /// overview scoring in `SearchScorer`.
    nonisolated(unsafe) static let searchRefinementProperties: [PartialKeyPath<MediaItem>] =
        refinementProperties + [\.cachedCreators, \.storedCast]

    nonisolated(unsafe) static let homeCandidateProperties: [PartialKeyPath<MediaItem>] = [
        \.id, \.typeValue, \.stateValue, \.isSoftDeleted, \.releaseDate,
        \.lastStateChangeDate, \.lastInteractionDate, \.cachedNextAiringDate, \.storedIsUpcoming,
        \.remainingEpisodesCount, \.storedProgress, \.storedSmartBadgeLabel
    ]

    nonisolated(unsafe) static let smartRuleProperties: [PartialKeyPath<MediaItem>] = [
        \.id, \.title, \.releaseDate, \.typeValue, \.stateValue, \.tasteValue,
        \.cachedGenres, \.cachedLanguage, \.cachedNetwork, \.storedSmartBadgeLabel
    ]
}
