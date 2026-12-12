import SwiftUI
import SwiftData

struct FilteredLibraryGridView: View {
    let filter: DiscoveryFilter
    let namespace: Namespace.ID
    @Binding var isSearchActive: Bool
    @Binding var searchText: String
    var onNavigateToSearch: ((String) -> Void)? = nil
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sleepManager) private var sleepManager

    @State private var items: [MediaThumbnailMetadata] = []
    @State private var networkColor: Color? = nil
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var totalCount = 0
    @State private var scopedStats: ScopedLibraryStats?
    @State private var showRecommendations = false
    @State private var recommendations: [MooreMetricsRecommendation] = []
    @State private var isLoadingRecommendations = false
    @State private var debugSelectedTraits: [String] = []
    @Environment(\.colorScheme) var colorScheme
    @State private var fetchTask: Task<Void, Never>? = nil
    @State private var updateTask: Task<Void, Never>? = nil
    @State private var loadMoreTask: Task<Void, Never>? = nil
    @State private var scopedStatsTask: Task<Void, Never>? = nil
    @State private var recsTask: Task<Void, Never>? = nil
    @State private var cachedLikedTitles: [String] = []
    @State private var cachedRecommendedDomain: String = "showdive"
    private func getFilterActor() -> MediaFilterActor {
        MediaFilterActor.shared(modelContainer: modelContext.container)
    }

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 20, alignment: .top)]
    private let pageSize = 50

    private var canShowRecommendations: Bool {
        MooreMetricsService.shared.isConfigured &&
        (filter.type == .studio || filter.type == .genre) &&
        !cachedLikedTitles.isEmpty
    }

    /// Day-grouped sections, recomputed only when `items` actually changes
    /// (fetch / load-more / single-item update) instead of on every body
    /// evaluation — Dictionary(grouping:) over the full list was the hot spot.
    @State private var weekdayGroups: [(Date?, [MediaThumbnailMetadata])] = []

    private static func groupByWeekday(_ items: [MediaThumbnailMetadata]) -> [(Date?, [MediaThumbnailMetadata])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: items) { item in
            item.releaseDate.map(calendar.startOfDay(for:))
        }
        return grouped.sorted { lhs, rhs in
            switch (lhs.key, rhs.key) {
            case let (left?, right?):
                return left < right
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            case (nil, nil):
                return false
            }
        }
    }

    private func refreshWeekdayGroups() {
        // Only the .onThisWeek layout renders weekday groups; grouping the whole
        // list on every append was main-actor work during the scroll gesture.
        guard filter.type == .onThisWeek else { return }
        weekdayGroups = Self.groupByWeekday(items)
    }

    var body: some View {
        Group {
            if isLoading {
                ScrollView {
                    // One container-level shimmer instead of 12 offscreen-masked
                    // per-cell animations.
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                        ForEach(0..<12, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .fill(Color.secondary.opacity(0.08))
                                .frame(width: 160, height: 240)
                        }
                    }
                    .padding(AppTheme.Spacing.pageMargin)
                    .shimmering()
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .transition(.opacity)
            } else if items.isEmpty && !isLoading {
                if !searchText.isEmpty {
                    LibraryEmptyStateView(
                        title: "No results for \"\(searchText)\"",
                        icon: "magnifyingglass",
                        description: "Try a different search term or clear the search to see all \(filter.name) titles.",
                        actionLabel: "Clear Search",
                        action: { searchText = "" }
                    )
                } else {
                    LibraryEmptyStateView(
                        title: "No \(filter.name) titles",
                        icon: "square.grid.3x3",
                        description: "There are no titles matching this \(filter.type.rawValue.lowercased()) in your library yet.",
                        actionLabel: "Browse Discovery",
                        action: { dismiss() }
                    )
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let stats = scopedStats, !items.isEmpty {
                            ScopedInsightsHeader(stats: stats, filterName: filter.name, filterType: filter.type)
                                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        }
                        if filter.type == .onThisWeek {
                            ForEach(Array(weekdayGroups.enumerated()), id: \.element.0) { groupIdx, group in
                                let day = group.0
                                let dayItems = group.1
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(day?.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) ?? "Unknown")
                                        .font(AppTheme.Font.heading)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, AppTheme.Spacing.pageMargin)
                                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                                        ForEach(Array(dayItems.enumerated()), id: \.element.id) { idx, metadata in
                                            NavigationLink(value: metadata.id) {
                                                MediaThumbnailView(
                                                    metadata: metadata, mode: .grid, namespace: namespace,
                                                    staggerIndex: idx)
                                                .equatable()
                                            }
                                            .buttonStyle(.interactive)
                                            .onAppear {
                                let isLastItemInDay = idx == dayItems.count - 1
                                let isLastGroup = groupIdx == weekdayGroups.count - 1
                                                if isLastItemInDay && isLastGroup {
                                                    loadMoreItems()
                                                }
                                            }
                                        }
                                    }
                                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                                }
                            }
                        } else {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, metadata in
                                    NavigationLink(value: metadata.id) {
                                        MediaThumbnailView(
                                            metadata: metadata, mode: .grid, namespace: namespace,
                                            staggerIndex: idx)
                                        .equatable()
                                    }
                                    .buttonStyle(.interactive)
                                    .onAppear {
                                        if idx == items.count - 1 {
                                            loadMoreItems()
                                        }
                                    }
                                }
                                if isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, AppTheme.Spacing.grid)
                                }
                            }
                            .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        }
                    }
                    .padding(.vertical, AppTheme.Spacing.pageMargin)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .trackFastScrollingEnv()
                .transition(.opacity)
                .background {
                    if let color = networkColor {
                        color.opacity(colorScheme == .dark ? 0.08 : 0.04)
                            .ignoresSafeArea()
                    }
                }
            }
        }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: isLoading)
        .navigationTitle(
            sleepManager.isAsleep
                ? ""
                : (filter.type == .language ? LanguageUtils.languageName(for: filter.name) : filter.name)
        )
        .toolbarMaterial(isSleeping: sleepManager.isAsleep)
        // Counter reads live in the leaf so ticks don't re-eval this whole body.
        .background {
            MediaStateLeafObserver(
                onSingleItemUpdate: { itemID in
                    updateSingleItem(id: itemID)
                    fetchScopedStats(afterInvalidation: true)
                },
                onFullRefresh: {
                    // Invalidation is owned by MediaStateService's debounced derived path
                    // (500ms) — wait past it before refetching so the cache is actually stale.
                    let itemID = MediaStateService.shared.lastChangedItemID
                    if let itemID = itemID {
                        updateSingleItem(id: itemID)
                        fetchScopedStats(afterInvalidation: true)
                    } else {
                        scopedStats = nil
                        fetchItems()
                        fetchScopedStats(afterInvalidation: true)
                    }
                }
            )
        }
        .task {
            fetchItems()
            if filter.type == .studio {
                fetchNetworkColor()
            }
        }
        .task {
            fetchScopedStats()
        }
        .onDisappear {
            fetchTask?.cancel()
            fetchTask = nil
            updateTask?.cancel()
            updateTask = nil
            loadMoreTask?.cancel()
            loadMoreTask = nil
            scopedStatsTask?.cancel()
            scopedStatsTask = nil
            recsTask?.cancel()
            recsTask = nil
            ImageCache.shared.cancelPrewarming()
        }
        .task {
            recomputeRecommendationData()
        }
        .overlay(alignment: .bottomTrailing) {
            if canShowRecommendations && !isLoading {
                Button {
                    fetchRecommendations()
                } label: {
                    HStack(spacing: 6) {
                        if isLoadingRecommendations {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                        }
                        Text("Discover More")
                            .font(AppTheme.Font.bodyBold)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.compact)
                    .background(.secondary)
                    .clipShape(Capsule())
                    .shadow(color: .secondary.opacity(0.3), radius: 8, y: 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLoadingRecommendations)
                .padding(AppTheme.Spacing.pageMargin)
            }
        }
        .sheet(isPresented: $showRecommendations) {
            RecommendationSheet(
                filterName: filter.name,
                filterType: filter.type,
                recommendations: recommendations,
                onDismiss: { showRecommendations = false },
                onSearch: { name in
                    showRecommendations = false
                    onNavigateToSearch?(name)
                },
                debugTraits: debugSelectedTraits
            )
        }
        .background {
            Button("") { dismiss() }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .opacity(0)
                // Shortcut vehicle only — hide from VoiceOver and the hit-test path.
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    private struct FilterQueryParameters {
        var network: [String] = []
        var language: [String] = []
        var genre: [String] = []
        var badge: String? = nil
        var provider: [String] = []
        var sortOrder: SortOrder = .alphabetical
    }

    /// Single source of truth for translating `filter` into filterAndSort parameters.
    private func queryParameters(includeSortOrder: Bool = true) -> FilterQueryParameters {
        var params = FilterQueryParameters()
        switch filter.type {
        case .studio, .network: params.network = filter.sourceNames ?? [filter.name]
        case .genre: params.genre = [filter.name]
        case .language: params.language = [filter.name]
        case .badge:
            params.badge = filter.name
            if includeSortOrder { params.sortOrder = .recentInteraction }
        case .provider: params.provider = [filter.name]
        case .onThisWeek:
            if includeSortOrder { params.sortOrder = .newestRelease }
        }
        return params
    }

    private func loadMoreItems() {
        guard !isLoadingMore && items.count < totalCount else { return }
        isLoadingMore = true
        let offset = items.count
        let filterActor = getFilterActor()
        let params = queryParameters()

        loadMoreTask?.cancel()
        loadMoreTask = Task {
            do {
                let libraryVersion = MediaStateService.shared.libraryChangeToken
                let result = try await filterActor.filterAndSort(
                    category: filter.type == .onThisWeek ? .onThisWeek : .all, searchText: "", sortOrder: params.sortOrder,
                    network: params.network, language: params.language, genre: params.genre, badge: params.badge, provider: params.provider,
                    limit: pageSize, offset: offset, pageOnly: true, libraryVersion: libraryVersion
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    items.append(contentsOf: result.displayed)
                    // Keep the total in step with the library: without this, a
                    // removal leaves `items.count < totalCount` true forever and
                    // the grid keeps requesting empty pages at the end.
                    totalCount = result.totalCount
                    refreshWeekdayGroups()
                    isLoadingMore = false
                    recomputeRecommendationData()
                }

                // Keep the next viewport warm without creating network work for an entire page.
                let session = ImageCache.shared.beginPrewarmSession(scope: .libraryPagination)
                ImageCache.shared.prewarmImages(
                    result.displayed,
                    limit: 12,
                    targetSize: .thumbSmall,
                    priority: .low,
                    session: session
                )
            } catch {
                if !(error is CancellationError) {
                    AppLogger.debug("Error loading more filtered items: \(error)")
                    await MainActor.run {
                        AppErrorState.shared.surfaceError("Couldn't load more titles")
                    }
                }
                await MainActor.run { isLoadingMore = false }
            }
        }
    }

    private func fetchScopedStats(afterInvalidation: Bool = false) {
        scopedStatsTask?.cancel()
        scopedStatsTask = Task {
            if afterInvalidation {
                // Land after MediaStateService's 500ms derived-cache invalidation so
                // we recompute against cleared state instead of racing a live cache.
                // Cold .task loads must NOT wait — stats appear immediately.
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
            }
            let actor = ScopedStatsActor(modelContainer: modelContext.container)
            let sections = ScopedStatsSections.visibleSections(for: filter.type)
            let stats = await actor.fetchScopedStats(filter: filter, sections: sections)
            guard !Task.isCancelled, stats.totalItems > 0 else { return }
            await MainActor.run { scopedStats = stats }
        }
    }

    private func fetchNetworkColor() {
        let name = filter.name
        let descriptor = FetchDescriptor<NetworkEntity>(predicate: #Predicate { $0.name == name })
        if let network = try? modelContext.fetch(descriptor).first, let hex = network.themeColorHex {
            self.networkColor = Color(hex: hex)
        }
    }

    private func fetchRecommendations() {
        recsTask?.cancel()
        let titles = cachedLikedTitles
        let domain = cachedRecommendedDomain
        let cacheKey = "\(filter.type.rawValue)_\(filter.name)_\(titles.sorted().joined(separator: "|"))"

        isLoadingRecommendations = true

        recsTask = Task {
            let inputCount = max(titles.count, 1)
            let results = await RecommendationService.fetchRecommendations(
                titles: titles,
                domain: domain,
                cachePrefix: "mm_rec_cache_",
                cacheKey: cacheKey
            ) { rec in
                MooreMetricsRecommendation(
                    id: rec.id,
                    name: rec.name,
                    score: inputCount > 1 ? rec.score / log2(Double(inputCount) + 1) : rec.score,
                    characteristics: rec.characteristics,
                    reason: rec.reason
                )
            }

            if results.isEmpty {
                AppErrorState.shared.showToast("No recommendations found", style: .info)
            }

            await MainActor.run {
                recommendations = results
                isLoadingRecommendations = false
                showRecommendations = true
            }
        }
    }

    private func recomputeRecommendationData() {
        // Recommendations only render for studio/genre filters (`canShowRecommendations`),
        // so avoid two full-list passes on every other page append.
        guard filter.type == .studio || filter.type == .genre else { return }
        cachedLikedTitles = items.filter { $0.tasteValue == "Love" || $0.tasteValue == "Like" }.map(\.title)
        let hasMovies = items.contains { $0.type == .movie }
        let hasTV = items.contains { $0.type == .tvShow }
        cachedRecommendedDomain = hasMovies && !hasTV ? "moviedive" : "showdive"
    }

    private func fetchItems() {
        fetchTask?.cancel()
        fetchTask = Task {
            let filterActor = getFilterActor()
            let params = queryParameters()

            do {
                let result = try await filterActor.filterAndSort(
                    category: filter.type == .onThisWeek ? .onThisWeek : .all, searchText: "", sortOrder: params.sortOrder,
                    network: params.network, language: params.language, genre: params.genre, badge: params.badge, provider: params.provider,
                    limit: pageSize, offset: 0,
                    libraryVersion: MediaStateService.shared.libraryChangeToken
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    self.items = result.displayed
                    self.refreshWeekdayGroups()
                    self.totalCount = result.totalCount
                    self.isLoading = false
                }
            } catch {
                if !(error is CancellationError) {
                    AppLogger.debug("Error fetching filtered items: \(error)")
                    await MainActor.run {
                        isLoading = false
                        AppErrorState.shared.surfaceError("Couldn't load this collection — try refreshing")
                    }
                }
            }
        }
    }

    private func updateSingleItem(id: PersistentIdentifier) {
        // Sort order is handled by the local re-sort below, so it is omitted here.
        let params = queryParameters(includeSortOrder: false)

        updateTask?.cancel()
        updateTask = Task {
            do {
                let filterActor = getFilterActor()
                let updatedMetadata = try await filterActor.fetchMetadataIfMatches(
                    for: id,
                    category: filter.type == .onThisWeek ? .onThisWeek : .all,
                    searchText: "",
                    network: params.network,
                    language: params.language,
                    genre: params.genre,
                    badge: params.badge,
                    provider: params.provider
                )
                if Task.isCancelled { return }
                
                await MainActor.run {
                    AppTheme.Animation.with(AppTheme.Animation.easeInOut) {
                        if let index = items.firstIndex(where: { $0.id == id }) {
                            if let updated = updatedMetadata {
                                items[index] = updated
                            } else {
                                items.remove(at: index)
                                totalCount = max(0, totalCount - 1)
                            }
                        } else if let updated = updatedMetadata {
                            items.append(updated)
                            totalCount += 1

                            // Re-sort the items list
                            switch filter.type {
                            case .badge:
                                items.sort { ($0.lastInteractionDate ?? Date.distantPast) > ($1.lastInteractionDate ?? Date.distantPast) }
                            case .onThisWeek:
                                items.sort { ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast) }
                            default:
                                items.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
                            }
                        }
                        refreshWeekdayGroups()
                    }
                }
            } catch {
                if !(error is CancellationError) {
                    AppLogger.debug("Error updating single item in FilteredLibraryGridView: \(error)")
                }
            }
        }
    }
}
