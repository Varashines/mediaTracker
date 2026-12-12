import SwiftUI
import SwiftData

private enum WatchFilter: String, CaseIterable {
    case all
    case movies
    case shows

    var title: String {
        switch self {
        case .all: return "All"
        case .movies: return "Movies"
        case .shows: return "TV Shows"
        }
    }

    var icon: String {
        switch self {
        case .all: return "rectangle.stack.fill"
        case .movies: return "film.fill"
        case .shows: return "tv.fill"
        }
    }
}

struct WatchedThisWeek: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @State private var movieItems: [MediaThumbnailMetadata] = []
    @State private var showItems: [MediaThumbnailMetadata] = []
    @State private var watchDates: [PersistentIdentifier: Date] = [:]
    @State private var isLoading = true
    @State private var lastScanToken: Int?
    @State private var filter: WatchFilter = .all
    @State private var hoveredPill: WatchFilter? = nil
    @State private var scroll = CarouselScrollState()
    @State private var refreshCoalesceTask: Task<Void, Never>?
    @State private var patchTask: Task<Void, Never>?
    @Namespace private var filterAnimation
    private let scrollSpace = "WTW_Scroll"

    private var filteredItems: [MediaThumbnailMetadata] {
        switch filter {
        case .all:
            return (movieItems + showItems).sorted {
                (watchDates[$0.id] ?? .distantPast) > (watchDates[$1.id] ?? .distantPast)
            }
        case .movies:
            return movieItems
        case .shows:
            return showItems
        }
    }

    private var filteredEmptyMessage: String {
        switch filter {
        case .all: return "Nothing watched this week"
        case .movies: return "No movies watched this week"
        case .shows: return "No TV shows watched this week"
        }
    }

    var body: some View {
        // Computed once per body eval — the .all case concatenates and sorts
        // live model arrays, and this was previously evaluated in both the
        // emptiness check below and the ForEach.
        let items = filteredItems

        return VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            WatchedThisWeekHeader(
                scroll: scroll,
                filter: filter,
                filterPills: AnyView(filterPills)
            )

            if isLoading && movieItems.isEmpty && showItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: AppTheme.Spacing.large) {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                .fill(AppTheme.Colors.surfaceSubtle(for: colorScheme))
                                .overlay {
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                        .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 1)
                                }
                                .frame(width: AppTheme.Thumbnail.small.width, height: AppTheme.Thumbnail.small.height)
                        }
                    }
                    .shimmering()
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .padding(.vertical, AppTheme.Spacing.medium - 1)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else if movieItems.isEmpty && showItems.isEmpty {
                HStack(spacing: AppTheme.Spacing.small) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(AppTheme.Font.title3)
                        .foregroundStyle(Color.semanticGreen(for: colorScheme).opacity(0.5))
                    Text("Nothing watched this week")
                        .font(AppTheme.Font.body)
                        .foregroundStyle(.tertiary)
                }
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, AppTheme.Spacing.small)
                } else if items.isEmpty {
                HStack(spacing: AppTheme.Spacing.small) {
                    Image(systemName: filter.icon)
                        .font(AppTheme.Font.title3)
                        .foregroundStyle(Color.semanticGreen(for: colorScheme).opacity(0.4))
                    Text(filteredEmptyMessage)
                        .font(AppTheme.Font.body)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, AppTheme.Spacing.small)
            } else {
                ScrollingHStack(space: scrollSpace, state: scroll) {
                    ForEach(items, id: \.id) { item in
                        NavigationLink(value: item.id) {
                            MediaThumbnailView(
                                metadata: item,
                                mode: .grid,
                                showTypeBadge: true
                            )
                            .equatable()
                            .frame(width: 160)
                        }
                        .buttonStyle(.interactive)
                    }
                }
                .fastScrollingEnvironment(state: scroll)
            }
        }
        .task {
            primeFromCache()
            if lastScanToken == nil {
                // First Home paint: let the rails settle before scanning the
                // whole library for this one row.
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            await fetchRecentItems()
        }
        .onDisappear {
            refreshCoalesceTask?.cancel()
            refreshCoalesceTask = nil
            patchTask?.cancel()
            patchTask = nil
        }
        // Leaf observer: counter ticks must not re-eval this row body.
        .background {
            MediaStateLeafObserver(
                onSingleItemUpdate: { id in patchRecentItem(id) },
                onFullRefresh: { scheduleCoalescedRecentRefresh() }
            )
        }
    }

    /// Coalesce undebounced full-refresh ticks into one pool refetch.
    private func scheduleCoalescedRecentRefresh() {
        refreshCoalesceTask?.cancel()
        refreshCoalesceTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await fetchRecentItems()
        }
    }

    /// Show the last known row instantly (even if the token moved on) so a
    /// revisit never flashes the skeleton while the scan runs.
    private func primeFromCache() {
        guard let token = RecentWatchedCache.token else { return }
        movieItems = RecentWatchedCache.movies
        showItems = RecentWatchedCache.shows
        watchDates = RecentWatchedCache.watchDates
        lastScanToken = token
        isLoading = false
    }

    private func storeCache() {
        RecentWatchedCache.token = lastScanToken
        RecentWatchedCache.movies = movieItems
        RecentWatchedCache.shows = showItems
        RecentWatchedCache.watchDates = watchDates
    }

    /// One-item change: only re-resolve that item's watch date instead of
    /// re-scanning the whole library. Unknown items fall back to a coalesced scan.
    private func patchRecentItem(_ id: PersistentIdentifier) {
        guard movieItems.contains(where: { $0.id == id }) || showItems.contains(where: { $0.id == id }) else {
            scheduleCoalescedRecentRefresh()
            return
        }
        patchTask?.cancel()
        patchTask = Task {
            let container = modelContext.container
            let date = await Task.detached(priority: .userInitiated) { () -> Date? in
                let context = ModelContext(container)
                guard let item = context.model(for: id) as? MediaItem else { return nil }
                return WatchActivityResolver.latestWatchDate(for: item, context: context)
            }.value
            guard !Task.isCancelled else { return }
            if let date {
                watchDates[id] = date
                if let index = movieItems.firstIndex(where: { $0.id == id }) {
                    let item = movieItems.remove(at: index)
                    movieItems.insert(item, at: 0)
                } else if let index = showItems.firstIndex(where: { $0.id == id }) {
                    let item = showItems.remove(at: index)
                    showItems.insert(item, at: 0)
                }
            } else {
                // No watch activity left for this item (e.g. unwatched) — let a
                // full pass re-evaluate eligibility.
                scheduleCoalescedRecentRefresh()
            }
            storeCache()
        }
    }

    private func fetchRecentItems() async {
        let token = MediaStateService.shared.libraryChangeToken
        guard token != lastScanToken else { return }
        let container = modelContext.container
        let (movies, shows) = await Task.detached(priority: .utility) { () -> ([RecentWatchedRow], [RecentWatchedRow]) in
            let backgroundContext = ModelContext(container)
            let candidates = WatchActivityResolver.candidates(
                types: [.movie, .tvShow],
                context: backgroundContext
            )
            // Hydrate display metadata on the background context; the main
            // actor only receives value snapshots.
            func rows(_ pool: [WatchActivityCandidate]) -> [RecentWatchedRow] {
                pool.compactMap { candidate in
                    guard let item = backgroundContext.model(for: candidate.id) as? MediaItem else { return nil }
                    return RecentWatchedRow(
                        id: candidate.id,
                        metadata: MediaThumbnailMetadata(item: item),
                        watchedAt: candidate.watchedAt
                    )
                }
            }
            return (
                rows(Self.fetchPool(type: .movie, candidates: candidates)),
                rows(Self.fetchPool(type: .tvShow, candidates: candidates))
            )
        }.value

        guard !Task.isCancelled else { return }
        movieItems = movies.map(\.metadata)
        showItems = shows.map(\.metadata)
        watchDates = Dictionary(uniqueKeysWithValues: (movies + shows).map { ($0.id, $0.watchedAt) })
        lastScanToken = token
        storeCache()
        isLoading = false
    }

    /// Watched this week; if fewer than `minCount` of a type, expand the window until we have 10.
    nonisolated private static func fetchPool(
        type: MediaType,
        candidates: [WatchActivityCandidate]
    ) -> [WatchActivityCandidate] {
        let minCount = 10
        let weekCap = 30
        let fillWindows: [TimeInterval] = [.days14, .days30]
        let candidates = candidates.filter { $0.type == type }

        // Phase 1 — strict "watched this week", no filling. Show the whole week.
        let week = WatchActivityResolver.recentCandidates(
            candidates: candidates,
            cutoff: Date(timeIntervalSinceNow: -.days7),
            limit: weekCap
        )
        if week.count >= minCount { return week }

        // Phase 2 — <10 this week → pull the last 10 from older history.
        var best = week
        for window in fillWindows {
            let results = WatchActivityResolver.recentCandidates(
                candidates: candidates,
                cutoff: Date(timeIntervalSinceNow: -window),
                limit: minCount
            )
            best = results
            if results.count >= minCount { return results }
        }
        let allTime = WatchActivityResolver.recentCandidates(
            candidates: candidates,
            cutoff: .distantPast,
            limit: minCount
        )
        return allTime.count >= best.count ? allTime : best
    }

    private var filterPills: some View {
        HStack(spacing: 2) {
            ForEach(WatchFilter.allCases, id: \.self) { option in
                filterPill(option)
            }
        }
        .padding(AppTheme.Spacing.micro)
        .background {
            Capsule().fill(AppTheme.Colors.cardFill(for: colorScheme))
        }
        .overlay {
            Capsule().stroke(
                AppTheme.Colors.strokeDefault(for: colorScheme),
                lineWidth: 0.5
            )
        }
    }

    private func filterPill(_ option: WatchFilter) -> some View {
        let isSelected = filter == option
        let isHovered = hoveredPill == option
        return Button {
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                filter = option
            }
            scroll.progress = 0
            FeedbackManager.shared.trigger(.click)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: option.icon)
                    .font(AppTheme.Font.caption2)
                Text(option.title)
                    .font(AppTheme.Font.caption2)
            }
            .foregroundStyle(isSelected ? AppTheme.Colors.accent.readableForeground : (isHovered ? Color.primary : Color.secondary))
            .padding(.horizontal, AppTheme.Spacing.small)
            .padding(.vertical, AppTheme.Spacing.micro)
            .background {
                if isSelected {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [AppTheme.Colors.accent, AppTheme.Colors.accent.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .matchedGeometryEffect(id: "activeFilterPill", in: filterAnimation)
                        .shadow(color: AppTheme.Colors.accent.opacity(0.35), radius: 4, y: 1)
                }
            }
            .overlay {
                if isSelected {
                    Capsule()
                        .stroke(Color.white.opacity(0.25), lineWidth: 0.5)
                        .matchedGeometryEffect(id: "activeFilterPillStroke", in: filterAnimation)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                hoveredPill = hovering ? option : nil
            }
        }
        .help(option.title)
        .accessibilityLabel(option.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Reads `scroll.progress` in isolation so preference ticks don't re-run
/// WatchedThisWeek's body (fetch, filter lists, card ForEach).
private struct WatchedThisWeekHeader: View {
    let scroll: CarouselScrollState
    let filter: WatchFilter
    let filterPills: AnyView

    var body: some View {
        SectionHeader(
            title: "Recently Watched",
            icon: "clock.fill",
            iconColor: .green,
            progressState: scroll,
            trailingAccessory: { filterPills }
        )
    }
}

/// Value snapshot of one pooled row, produced entirely off the main actor.
private struct RecentWatchedRow: Sendable {
    let id: PersistentIdentifier
    let metadata: MediaThumbnailMetadata
    let watchedAt: Date
}

/// Survives view recreation (category switches, Home remounts) so the row
/// renders instantly from the last scan instead of showing the skeleton again.
@MainActor
private enum RecentWatchedCache {
    static var token: Int?
    static var movies: [MediaThumbnailMetadata] = []
    static var shows: [MediaThumbnailMetadata] = []
    static var watchDates: [PersistentIdentifier: Date] = [:]
}
