import SwiftData
import SwiftUI
import AppKit

/// Which cast to show in the Top Cast section. Defaults to the full series;
/// "this season" shows the selected season's per-season cast.
private enum CastScope: String, CaseIterable {
    case series
    case season
}

struct DetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sleepManager) private var sleepManager

    @State private var viewModel: DetailViewModel
    @State private var showingCollectionPicker = false
    @State private var showDeleteConfirmation = false
    @State private var showNavTitle = false
    @State private var showMoodBanner = false
    @State private var showSharePreview = false
    @State private var showSynopsisReader = false
    @State private var isHoveringRefresh = false
    @State private var isHoveringShare = false
    @State private var isHoveringDelete = false
    @State private var isTitleCopied = false
    @State private var titleCopiedTask: Task<Void, Never>?
    @State private var castScope: CastScope = .series
    @State private var selectedSeasonNumber: Int?
    /// Cached count of non-specials seasons, recomputed only when seasons count changes
    /// rather than re-traversing liveModels multiple times per body eval.
    @State private var cachedRealSeasonCount: Int = 0
    /// Sorted per-season cast, recomputed only when the season selection or
    /// cast data changes — sorting liveModels on every body eval was wasted work.
    @State private var cachedSeasonCast: [SeasonCastMember]?
    @State private var isLoadingSeasonCast = false
    @State private var seasonCastTask: Task<Void, Never>?
    @FocusState private var deleteCancelFocused: Bool
    @FocusState private var synopsisCloseFocused: Bool


    var onSearchActor: ((String) -> Void)? = nil
    var namespace: Namespace.ID? = nil

    init(item: MediaItem, namespace: Namespace.ID? = nil, onSearchActor: ((String) -> Void)? = nil)
    {
        _viewModel = State(initialValue: DetailViewModel(item: item))
        self.onSearchActor = onSearchActor
        self.namespace = namespace
    }

    /// The selected season's cast, sorted by per-season episode count.
    /// nil when there's no TV season selected or no season-cast data loaded yet.
    private func computeSeasonScopeCast() -> [SeasonCastMember]? {
        guard viewModel.item.type == .tvShow,
              let tv = viewModel.item.tvShowDetails,
              let snum = selectedSeasonNumber,
              let season = tv.seasons.first(where: { $0.seasonNumber == snum }),
              !season.seasonCast.isEmpty else { return nil }
        // Snapshot sort keys into plain values to avoid accessing SwiftData-backed
        // properties during the sort comparator — concurrent background writes
        // (e.g. mergeSeasonCast) can invalidate models mid-sort, triggering an
        // EXC_BREAKPOINT assertion.
        let members = season.seasonCast.liveModels
        let snapshots = members.map { m in (member: m, episodeCount: m.episodeCount, order: m.order) }
        return snapshots
            .sorted { a, b in
                if a.episodeCount != b.episodeCount { return a.episodeCount > b.episodeCount }
                return a.order < b.order
            }
            .map(\.member)
    }

    private func refreshSeasonCastCache() {
        cachedSeasonCast = computeSeasonScopeCast()
    }

    @ViewBuilder
    private var castBody: some View {
        if viewModel.item.type != .tvShow || castScope == .series || !showCastScopeToggle {
            CastSectionView(cast: viewModel.item.displayCast, themeColor: effectiveThemeColor) { actorName in
                onSearchActor?(actorName)
            }
        } else if let seasonCast = cachedSeasonCast {
            SeasonCastSection(cast: seasonCast, themeColor: effectiveThemeColor) { actorName in
                onSearchActor?(actorName)
            }
        } else if isLoadingSeasonCast {
            HStack(spacing: AppTheme.Spacing.small) {
                ProgressView().controlSize(.small)
                Text("Loading season cast…")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, AppTheme.Spacing.small)
        } else {
            HStack(spacing: AppTheme.Spacing.small) {
                Text("Season cast not loaded yet.")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.secondary)
                Button("Fetch") { fetchSeasonCast() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.vertical, AppTheme.Spacing.small)
        }
    }

    private func refreshRealSeasonCount() {
        guard viewModel.item.type == .tvShow, let tv = viewModel.item.tvShowDetails else {
            cachedRealSeasonCount = 0
            return
        }
        cachedRealSeasonCount = tv.seasons.liveModels.filter { $0.seasonNumber > 0 }.count
    }

    /// Whether the Series | This season toggle should show: only for multi-season
    /// TV shows, and not when the selected season is Season 0 (specials).
    private var showCastScopeToggle: Bool {
        guard viewModel.item.type == .tvShow else { return false }
        guard cachedRealSeasonCount > 1 else { return false }
        return (selectedSeasonNumber ?? 0) != 0
    }

    /// Stable identity for the cast body, so switching between the series scope
    /// and different seasons triggers a single smooth transition.
    private var castKey: String {
        if viewModel.item.type != .tvShow || castScope == .series || !showCastScopeToggle {
            return "series"
        }
        return "season-\(selectedSeasonNumber ?? 0)"
    }

    private func ensureSeasonCastLoaded() {
        guard viewModel.item.type == .tvShow,
              let tv = viewModel.item.tvShowDetails,
              let snum = selectedSeasonNumber,
              let season = tv.seasons.first(where: { $0.seasonNumber == snum }),
              season.seasonCast.isEmpty else { return }
        fetchSeasonCast()
    }

    private func fetchSeasonCast() {
        guard let tv = viewModel.item.tvShowDetails, let snum = selectedSeasonNumber else { return }
        let container = modelContext.container
        let tmdbID = tv.tmdbID
        seasonCastTask?.cancel()
        isLoadingSeasonCast = true
        seasonCastTask = Task {
            let service = BackgroundDataService(modelContainer: container)
            await service.refreshSeasonCast(tmdbID: tmdbID, seasonNumber: snum)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                isLoadingSeasonCast = false
                if selectedSeasonNumber == snum { refreshSeasonCastCache() }
            }
        }
    }

    var body: some View {
        ZStack {
            if viewModel.item.modelContext == nil {
                AppTheme.Colors.neutralBackground(for: colorScheme).ignoresSafeArea()
            } else {
                contentOverlay
            }

        }
    }

    @ViewBuilder
    private var backgroundMesh: some View {
        ZStack {
            AppTheme.Colors.neutralBackground(for: colorScheme)
                .ignoresSafeArea()

            if viewModel.hasDerivedThemeColor {
                // Layer 2+3: Atmospheric poster bloom. Static radial gradients only —
                // a full-window MeshGradient re-rasterizes on every scroll frame.
                if AppThemeCoordinator.isReducingVisualEffects {
                    reducedAtmosphere
                } else {
                    atmosphericGradients
                }
            }
        }
    }

    @ViewBuilder
    private var reducedAtmosphere: some View {
        viewModel.themeColor.opacity(colorScheme == .dark ? 0.14 : 0.09)
            .ignoresSafeArea()
        if let muted = viewModel.mutedThemeColor {
            muted.opacity(colorScheme == .dark ? 0.05 : 0.03)
                .ignoresSafeArea()
        }
    }

    private var atmosphericGradients: some View {
        ZStack {
            // Layer 2: Radial bloom from top-right (keeps the poster side clean)
            // Uses DetailViewModel's precomputed luminousAccent — same value,
            // skips OKLCH math on every body eval.
            RadialGradient(
                colors: [
                    viewModel.luminousAccentColor.opacity(colorScheme == .dark ? 0.13 : 0.22),
                    .clear
                ],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 700
            )
            .ignoresSafeArea()

            // Layer 3: Subtle counter-bloom from bottom-right
            if let muted = viewModel.mutedThemeColor {
                RadialGradient(
                    colors: [
                        muted.hueShift(by: 0.08).luminousAccent(colorScheme: colorScheme).opacity(colorScheme == .dark ? 0.05 : 0.08),
                        .clear
                    ],
                    center: .bottomTrailing,
                    startRadius: 0,
                    endRadius: 500
                )
                .ignoresSafeArea()
            }

            topChrome
        }
        // Static radial gradients — no need to force an offscreen composite
        // pass on every Detail body eval (compositingGroup was pure overhead
        // for static content that never re-renders mid-scroll).
    }

    /// Layer 4: Narrow top-edge chrome so the poster color "bleeds" into the toolbar area.
    private var topChrome: some View {
        LinearGradient(
            colors: [
                viewModel.luminousAccentColor.opacity(colorScheme == .dark ? 0.10 : 0.18),
                .clear
            ],
            startPoint: .top,
            endPoint: UnitPoint(x: 0.5, y: 0.28)
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var contentOverlay: some View {
        ZStack {
            backgroundMesh

            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTheme.Spacing.xLarge) {
                    headerSection
                    if showMoodBanner {
                        MoodCaptureBanner(
                            mediaType: viewModel.item.type,
                            onSelectMood: { mood in
                                // Dismiss first so the banner reacts on the click frame.
                                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                    showMoodBanner = false
                                }
                                viewModel.item.mood = mood.rawValue
                                FeedbackManager.shared.trigger(.moodSelected(mood))
                                Task { @MainActor in
                                    viewModel.item.commitChange(dirty: [.badge])
                                    AppErrorState.shared.showToast("Mood: \(mood.rawValue)", style: .info)
                                }
                            },
                            onDismiss: {
                                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                    showMoodBanner = false
                                }
                            }
                        )
                        .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        .if(!AppThemeCoordinator.isReducingVisualEffects) {
                            $0.transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    tmdbWarningSection
                    castAndTrackingSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .padding(.vertical, AppTheme.Spacing.section)
            }
            .scrollBounceBehavior(.always)
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y > (AppTheme.Spacing.section - 30)
            } action: { _, shouldShow in
                if showNavTitle != shouldShow {
                    showNavTitle = shouldShow
                }
            }

            floatingActionBar
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 16)
            .allowsHitTesting(!showDeleteConfirmation && !showSharePreview && !showSynopsisReader)

            Button("") { dismiss() }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                // An overlay is a modal step. Leaving its page behind it with the
                // same shortcut dismissed the detail instead of the overlay.
                .disabled(showDeleteConfirmation || showSharePreview || showSynopsisReader)
                .hidden()
        }
        .overlay {
            if showDeleteConfirmation {
                deleteConfirmationOverlay
                    .transition(.opacity)
            }
            if showSharePreview {
                SharePreviewPopup(
                    item: viewModel.item,
                    onDismiss: { AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showSharePreview = false } }
                )
                .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
            if showSynopsisReader {
                synopsisReaderOverlay
                    .transition(
                        AppThemeCoordinator.isReducingVisualEffects
                            ? .opacity
                            : .scale(scale: 0.94).combined(with: .opacity)
                    )
            }
        }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: showSharePreview)
        .toolbar { detailToolbar }
        .toolbarMaterial(isSleeping: sleepManager.isAsleep)
        .toolbarRole(.editor)
        .navigationTitle(showNavTitle ? viewModel.item.title : "Details")
        .onAppear {
            viewModel.refreshData()
            refreshRealSeasonCount()
            refreshSeasonCastCache()
            if RecommendationService.currentProvider == .tmdb {
                viewModel.fetchRecommendations(isAutomatic: true)
            }
        }
        .onChange(of: viewModel.item.tvShowDetails?.seasons.count) { _, _ in
            refreshRealSeasonCount()
            refreshSeasonCastCache()
        }
        .onDisappear {
            seasonCastTask?.cancel()
            seasonCastTask = nil
            viewModel.cancelTasks()
        }
        .userActivity("com.vara.MediaTracker.viewItem") { activity in
            activity.title = viewModel.item.title
            activity.userInfo = ["id": viewModel.item.id]
            activity.isEligibleForSearch = true
            activity.persistentIdentifier = viewModel.item.id
            activity.requiredUserInfoKeys = ["id"]
        }
        .sheet(isPresented: $showingCollectionPicker) {
            CollectionPickerView(item: viewModel.item)
                .frame(minWidth: 350, maxWidth: 450)
        }
        .onChange(of: viewModel.item.themeColorHex) { _, newHex in
            if newHex != nil {
                viewModel.updateThemeColor()
            }
        }
        // Structured, and cancelled with the view: the extraction outlives neither the view nor the
        // container it was handed. Started from `init` it did both, which is a crash in the suite.
        .task {
            await viewModel.extractThemeColorIfNeeded()
        }
        .onChange(of: colorScheme) { _, newScheme in
            viewModel.refreshSchemeColors(for: newScheme)
        }
        .tint(effectiveThemeColor)
        .background {
            // Leaf observer: refreshedItemID ticks must not re-eval this whole body.
            MediaStateLeafObserver(
                onRefreshedItem: { newID in
                    if let id = newID, id == viewModel.item.id {
                        viewModel.refreshLocalItem()
                    }
                }
            )
            if !showDeleteConfirmation && !showSharePreview && !showSynopsisReader {
                keyboardShortcutButtons
                    .opacity(0)
                    // Invisible shortcut vehicles must not appear to VoiceOver or take clicks.
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    private var effectiveThemeColor: Color {
        viewModel.themeColor
    }

    private var keyboardShortcutButtons: some View {
        Group {
            Button("") {
                if viewModel.item.type == .tvShow {
                    switch viewModel.markNextEpisodeWatched() {
                    case .marked(let episode):
                        FeedbackManager.shared.trigger(.markWatched)
                        AppErrorState.shared.showToast("Marked S\(episode.seasonNumber) • E\(episode.episodeNumber) watched", style: .success)
                    case .loading:
                        AppErrorState.shared.showToast("Loading episodes…", style: .info)
                    case .allWatched:
                        AppErrorState.shared.showToast("All episodes watched", style: .info)
                    case .unavailable:
                        AppErrorState.shared.showToast("Episodes are unavailable right now", style: .warning)
                    }
                } else {
                    viewModel.toggleWatched()
                    FeedbackManager.shared.trigger(.markWatched)
                    AppErrorState.shared.showToast(
                        viewModel.item.state == .completed ? "Marked as watched" : "Moved to wishlist",
                        style: .success
                    )
                }
            }
            .keyboardShortcut(.space, modifiers: [])

            Button("") {
                viewModel.cycleStatus()
                AppErrorState.shared.showToast(
                    "Moved to \(viewModel.item.state?.displayName ?? "new status")",
                    style: .success
                )
            }
            .keyboardShortcut("w", modifiers: [])

            Button("") {
                presentSynopsisReader()
            }
            .keyboardShortcut("i", modifiers: [])
            .help("More about this title")
        }
    }

    /// Single entry point for the synopsis/genres popup, so the button, the `i`
    /// shortcut and the expander all stage it identically.
    private func presentSynopsisReader() {
        AppTheme.Animation.with(AppTheme.Animation.readerExpand) { showSynopsisReader = true }
    }

    private var headerSection: some View {
        DetailHeaderSection(
            viewModel: viewModel,
            onSynopsisExpand: presentSynopsisReader
        )
    }

    @ViewBuilder
    private var tmdbWarningSection: some View {
        let hasNoGenres = viewModel.item.type == .movie && viewModel.item.cachedGenres.isEmpty
        let hasNoNetwork = viewModel.item.type == .tvShow && viewModel.item.cachedNetwork == nil

        if hasNoGenres || hasNoNetwork {
            if !APIClient.shared.isTMDBConfigured {
                HStack(spacing: AppTheme.Spacing.tiny) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(Color.semanticGold(for: colorScheme))
                    Text("Please add your TMDB API Key in Settings to see more details.")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, AppTheme.Spacing.small)
                .padding(.vertical, AppTheme.Spacing.micro)
                .background(
                    Capsule()
                        .fill(Color.semanticGold(for: colorScheme).opacity(0.12))
                )
            }
        }
    }

    @ViewBuilder
    private var castAndTrackingSection: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.xLarge) {
            // 1. TV TRACKING (Modular Card)
            if viewModel.item.type == .tvShow, let tv = viewModel.item.tvShowDetails {
                ModularSection(title: "Seasons & Episodes", icon: "square.stack.3d.down.right.fill", color: effectiveThemeColor) {
                    TVTrackingView(
                        tvDetails: tv,
                        themeColor: effectiveThemeColor,
                        isRefreshing: viewModel.isRefreshing,
                        onWatchedToggle: {
                            viewModel.item.lastInteractionDate = Date()
                            viewModel.item.syncCachedProperties(dirty: [.progress, .badge])
                        },
                        onSeasonSelected: { season in viewModel.fetchEpisodes(for: season) },
                        onSeasonCompleted: {
                            // Handled via badge/haptic
                        },
                        selectedSeasonNumber: $selectedSeasonNumber
                    )
                    .padding(.top, 4)
                }
            }

            // 2. TOP CAST (Modular Card)
            let showCastSection = !viewModel.item.displayCast.isEmpty || cachedSeasonCast != nil
            if showCastSection {
                ModularSection(title: (castScope == .season && showCastScopeToggle) ? "Top Cast · Season \(selectedSeasonNumber ?? 0)" : "Top Cast", icon: "person.2.fill", color: effectiveThemeColor) {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                        if showCastScopeToggle {
                            CastScopeToggle(scope: $castScope, themeColor: effectiveThemeColor)
                        }
                        castBody
                            .id(castKey)
                            .if(!AppThemeCoordinator.isReducingVisualEffects) {
                                $0.transition(.opacity)
                            }
                    }
                    .padding(.top, 4)
                    .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: castKey)
                }
                .onChange(of: castScope) { _, newScope in
                    if newScope == .season { ensureSeasonCastLoaded() }
                    refreshSeasonCastCache()
                }
                .onChange(of: selectedSeasonNumber) { _, _ in
                    if castScope == .season && !showCastScopeToggle {
                        castScope = .series
                    } else if castScope == .season {
                        ensureSeasonCastLoaded()
                    }
                    refreshSeasonCastCache()
                }
            }

            // 3. RECOMMENDATIONS (Modular Card)
            DetailRecommendationsSection(
                viewModel: viewModel,
                colorScheme: colorScheme,
                onSearchActor: onSearchActor,
                onSelectRecommendation: handleRecommendationSelection
            )
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            HStack(spacing: 0) {
                Button {
                    viewModel.refreshData(force: true)
                } label: {
                    Group {
                        if viewModel.isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(isHoveringRefresh ? AppTheme.Colors.surfaceMuted(for: colorScheme) : .clear)
                    )
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .disabled(viewModel.isRefreshing)
                .keyboardShortcut("r", modifiers: [.command])
                .help("Refresh metadata")
                .accessibilityLabel("Refresh metadata")
                .onHover { isHoveringRefresh = $0 }

                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)

                Button {
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showSharePreview = true }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(isHoveringShare ? AppTheme.Colors.surfaceMuted(for: colorScheme) : .clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
                .contentShape(Circle())
                .keyboardShortcut("s", modifiers: .command)
                .help("Share collectible card (⌘S)")
                .accessibilityLabel("Share collectible card")
                .onHover { isHoveringShare = $0 }

                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)

                Button(role: .destructive) {
                    if AppThemeCoordinator.isReducingVisualEffects {
                        showDeleteConfirmation = true
                    } else {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            showDeleteConfirmation = true
                        }
                    }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.semanticRed(for: colorScheme))
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .fill(isHoveringDelete ? Color.red.opacity(0.12) : .clear)
                        )
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .keyboardShortcut(.delete, modifiers: [.command])
                .sensoryFeedback(.error, trigger: showDeleteConfirmation)
                .help("Delete from library")
                .accessibilityLabel("Delete from library")
                .accessibilityAddTraits(.isButton)
                .onHover { isHoveringDelete = $0 }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(AppTheme.Colors.surfaceMuted(for: colorScheme))
                )
            .overlay(
                Capsule()
                    .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 0.5)
            )
        }
    }

    // MARK: - Actions

    private func handleRecommendationSelection(_ recItem: MediaSearchResult, uniqueID: String, isPresent: Bool) {
        if isPresent {
            // The title is already in the library. Search for its title was a
            // different destination; route to the title itself.
            NavigationRouter.shared.pendingSpotlightItemID = uniqueID
        } else {
            // Title not in library: add to library
            let container = modelContext.container
            Task {
                let service = BackgroundDataService(modelContainer: container)
                let (id, isExisting) = await service.createNewMediaItem(
                    uniqueID: uniqueID,
                    tmdbID: Int(recItem.id) ?? 0,
                    type: recItem.type,
                    title: recItem.title,
                    overview: recItem.overview,
                    posterURL: recItem.posterURL,
                    releaseDateString: recItem.releaseDate
                )
                if isExisting {
                    AppErrorState.shared.showToast("Already in Library", style: .info)
                } else {
                    AppErrorState.shared.showToast("Added to Library", style: .success)
                    FeedbackManager.shared.trigger(.addToLibrary)
                }
                if id != nil {
                    await MainActor.run {
                        MediaStateService.shared.postMediaStateChanged(itemID: id)
                    }
                }
            }
        }
    }

    private func openTrailer() {
        guard let key = viewModel.trailerKey,
              let url = URL(string: "https://www.youtube.com/watch?v=\(key)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func copyTitle() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewModel.item.title, forType: .string)
        AppErrorState.shared.showToast("Title copied", style: .success)

        isTitleCopied = true
        titleCopiedTask?.cancel()
        titleCopiedTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            isTitleCopied = false
        }
    }

    @ViewBuilder
    private var floatingActionBar: some View {
        HStack(spacing: 4) {
            if viewModel.trailerKey != nil {
                actionChip(
                    icon: "play.rectangle.fill",
                    label: "Trailer",
                    action: openTrailer
                )
            }

            actionChip(
                icon: "folder.badge.plus",
                label: "Add to Collection",
                action: { showingCollectionPicker = true }
            )
            .keyboardShortcut("l", modifiers: [.command])

            if isTitleCopied {
                actionChip(
                    icon: "checkmark",
                    label: "Copied",
                    action: {}
                )
            } else {
                actionChip(
                    icon: "doc.on.doc",
                    label: "Copy Title",
                    action: copyTitle
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
            .background {
                // Flat accent-tinted capsule — dual material+gradient shadows
                // on the floating bar were re-composited every scroll frame.
                ZStack {
                    Capsule()
                        .fill(AppTheme.Colors.neutralBackground(for: colorScheme).opacity(0.95))

                    if viewModel.hasDerivedThemeColor {
                        Capsule()
                            .fill(effectiveThemeColor.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    }
                }
            }
            .overlay(
                Capsule()
                    .stroke(
                        viewModel.hasDerivedThemeColor
                            ? effectiveThemeColor.opacity(colorScheme == .dark ? 0.35 : 0.25)
                            : Color.primary.opacity(0.08),
                        lineWidth: 0.8
                    )
            )
            .shadow(color: Color.black.opacity(0.20), radius: 8, y: 3)
    }

    private func actionChip(icon: String, label: String, action: @escaping () -> Void) -> some View {
        ActionChipButton(icon: icon, label: label, action: action)
    }

    @ViewBuilder
    private var synopsisReaderOverlay: some View {
        ZStack {
            // Plain contrast veil, no blur.
            Color.black.opacity(colorScheme == .dark ? 0.55 : 0.4)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    AppTheme.Animation.with(AppTheme.Animation.readerExpand) { showSynopsisReader = false }
                }
                .transition(.opacity)

            VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
                HStack(spacing: AppTheme.Spacing.tiny) {
                    Image(systemName: "quote.opening")
                        .font(AppTheme.Font.title)
                        .foregroundStyle(effectiveThemeColor)
                    Text("SYNOPSIS")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                        .kerning(AppTheme.Kerning.wide)
                    Spacer()
                    Button {
                        AppTheme.Animation.with(AppTheme.Animation.readerExpand) { showSynopsisReader = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(AppTheme.Font.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .contentShape(Circle())
                    .focused($synopsisCloseFocused)
                    .help("Close")
                    .accessibilityLabel("Close synopsis")
                }

                Text(viewModel.item.title)
                    .font(AppTheme.Font.title3)
                    .foregroundStyle(effectiveThemeColor.highContrastAccent(colorScheme: colorScheme))

                // Genres live here rather than in the header: they are reference
                // detail, and the synopsis card already has a full-height popup to
                // hold them without adding another row above the synopsis.
                if !viewModel.item.cachedGenres.isEmpty {
                    Text(viewModel.item.cachedGenres.joined(separator: " · "))
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, AppTheme.Spacing.tiny)
                }

                let textHeight = synopsisContentHeight(for: viewModel.item.overview)
                ScrollView(showsIndicators: false) {
                    Text(viewModel.item.overview)
                        .font(AppTheme.Font.bodyMedium)
                        .lineSpacing(AppTheme.Spacing.tiny)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .frame(height: textHeight)
            }
            .padding(AppTheme.Spacing.large)
            .frame(maxWidth: 600)
            .background {
                GlassCard(color: effectiveThemeColor, material: .ultraThinMaterial, cornerRadius: AppTheme.Radius.medium, shadowed: false) {
                    Color.clear
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
            .shadow(color: effectiveThemeColor.opacity(colorScheme == .dark ? 0.2 : 0.08), radius: 16, y: 4)
            .padding(.horizontal, 60)
            // Stages in place: scale + fade. No geometry coupling, so the
            // inline card underneath can never move.
            .transition(.scale(scale: 0.94).combined(with: .opacity))
            .animation(AppTheme.Animation.adaptive(AppTheme.Animation.readerExpand), value: showSynopsisReader)

            Button("") {
                AppTheme.Animation.with(AppTheme.Animation.readerExpand) { showSynopsisReader = false }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .hidden()
        }
        // A2: veil runs the same overshoot-free spring as the card staging.
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.readerExpand), value: showSynopsisReader)
        .onExitCommand {
            AppTheme.Animation.with(AppTheme.Animation.readerExpand) { showSynopsisReader = false }
        }
        .onAppear {
            synopsisCloseFocused = true
        }
    }

    private func synopsisContentHeight(for text: String) -> CGFloat {
        guard !text.isEmpty else { return 40 }
        let font: NSFont
        if let descriptor = NSFont.systemFont(ofSize: 15, weight: .medium).fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: descriptor, size: 15) {
            font = rounded
        } else {
            font = NSFont.systemFont(ofSize: 15, weight: .medium)
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = AppTheme.Spacing.tiny
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: 552, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: style]
        )
        let calculated = ceil(rect.height) + 6
        return min(max(calculated, 40), 170)
    }

    private var deleteConfirmationOverlay: some View {
        ZStack {
            Group {
                if AppThemeCoordinator.isReducingVisualEffects {
                    Color.black.opacity(colorScheme == .dark ? 0.4 : 0.25)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { showDeleteConfirmation = false }
                } else {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                        .overlay(Color.black.opacity(colorScheme == .dark ? 0.25 : 0.12))
                        .contentShape(Rectangle())
                        .onTapGesture { showDeleteConfirmation = false }
                }
            }
            .transition(.opacity)

            VStack(spacing: AppTheme.Spacing.compact) {
                if let posterURL = viewModel.item.effectivePosterURL, let url = URL(string: posterURL) {
                    CachedImage(url: url, targetSize: AppTheme.Thumbnail.tiny) { _ in } placeholder: {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.1))
                    }
                    .frame(width: 80, height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.bottom, 4)
                }

                Text("Are you sure?")
                    .font(AppTheme.Font.subtitle)
                    .foregroundStyle(.primary)

                Text(viewModel.item.title)
                    .font(AppTheme.Font.title3)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)

                Text("will be removed")
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)

                HStack(spacing: 24) {
                    Button {
                        showDeleteConfirmation = false
                    } label: {
                        Text("No")
                            .font(AppTheme.Font.bodyMedium)
                            .foregroundStyle(Color.semanticGreen(for: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .focused($deleteCancelFocused)

                    Button {
                        deleteItem()
                    } label: {
                        Text("Yes")
                            .font(AppTheme.Font.bodyMedium)
                            .foregroundStyle(Color.semanticRed(for: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .padding(.top, 6)
            }
            .padding(AppTheme.Spacing.large)
            .frame(maxWidth: 280)
            .background {
                GlassCard(color: effectiveThemeColor, material: .ultraThinMaterial, cornerRadius: AppTheme.Radius.large, shadowed: false) {
                    Color.clear
                }
            }
            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
            .shadow(color: effectiveThemeColor.opacity(colorScheme == .dark ? 0.2 : 0.08), radius: 16, y: 4)
            .padding(.horizontal, 80)
            .transition(.scale(scale: 0.95).combined(with: .opacity))
        }
        .onExitCommand {
            showDeleteConfirmation = false
        }
        .onAppear {
            deleteCancelFocused = true
        }
    }

    private func deleteItem() {
        guard !viewModel.item.isDeleted else { return }
        let itemToDelete = viewModel.item
        let itemID = itemToDelete.id
        let itemType = itemToDelete.type ?? .movie
        let network = itemToDelete.cachedNetwork
        let genres = itemToDelete.cachedGenres
        let lang = itemToDelete.cachedLanguage
        let badge = itemToDelete.storedSmartBadgeLabel
        let providers = itemToDelete.cachedWatchProviders
        let persistentID = itemToDelete.persistentModelID

        showDeleteConfirmation = false
        FeedbackManager.shared.trigger(.removeFromLibrary)

        // Soft-delete so the user can undo within the 5s window.
        itemToDelete.softDelete()
        NotificationManager.shared.cancelNotification(id: itemID, type: itemType)

        let undo: @MainActor () -> Void = { [modelContext] in
            guard let live = modelContext.model(for: persistentID) as? MediaItem, !live.isDeleted else { return }
            live.restoreFromSoftDelete()
        }

        AppErrorState.shared.showToast(
            "Removed \"\(itemToDelete.title)\"",
            style: .warning,
            duration: 5,
            undoAction: undo
        )

        Task {
            try? await Task.sleep(for: .milliseconds(250))
            dismiss()
        }

        // Discovery entity counts are only adjusted after the undo window closes,
        // so an undo within 5s leaves the hub counts intact.
        let container = modelContext.container
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(5))
            if Task.isCancelled { return }
            let context = ModelContext(container)
            if let live = context.model(for: persistentID) as? MediaItem, live.isSoftDeleted {
                let backgroundService = BackgroundDataService(modelContainer: container)
                await backgroundService.deleteMediaItem(id: itemID)

                let sync = DiscoverySyncService(modelContainer: container)
                await sync.updateItemDeleted(network: network, genres: genres, language: lang, badge: badge, providers: providers)

                try? await Task.sleep(for: .seconds(0.3))
                await MainActor.run {
                    MediaStateService.shared.postMediaStateChanged()
                }
            }
        }
    }

}

private struct ActionChipButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .imageScale(.small)
                Text(label)
                    .font(AppTheme.Font.caption)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                Capsule()
                    .fill(isHovered
                        ? AnyShapeStyle(.ultraThinMaterial)
                        : AnyShapeStyle(Color.clear))
                    .overlay {
                        if isHovered {
                            Capsule()
                                .stroke(AppTheme.Colors.strokeHover(for: colorScheme), lineWidth: 0.5)
                        }
                    }
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isHovered ? .primary : .secondary)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
        .onHover { hovering in
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Cast Scope Toggle

private struct CastScopeToggle: View {
    @Binding var scope: CastScope
    let themeColor: Color
    @Environment(\.colorScheme) var colorScheme
    @Namespace private var sliderNamespace

    private func label(_ value: CastScope) -> String {
        switch value {
        case .series: return "Series"
        case .season: return "This season"
        }
    }

    private func icon(_ value: CastScope) -> String {
        switch value {
        case .series: return "square.stack.3d.up.fill"
        case .season: return "calendar"
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(CastScope.allCases, id: \.self) { option in
                scopePill(option)
            }
        }
        .padding(3)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
        }
    }

    private func scopePill(_ value: CastScope) -> some View {
        let isSelected = scope == value
        let contrast = themeColor.readableForeground
        return Button {
            AppTheme.Animation.with(AppTheme.Animation.springGentle) {
                scope = value
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon(value))
                Text(label(value))
            }
            .font(AppTheme.Font.caption)
            .padding(.horizontal, AppTheme.Spacing.smallMedium)
            .padding(.vertical, AppTheme.Spacing.tiny)
            .foregroundStyle(isSelected ? contrast : .secondary)
            .background {
                if isSelected {
                    Capsule()
                        .fill(themeColor)
                        .matchedGeometryEffect(id: "castScopeSlider", in: sliderNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Header Section

/// Owns the view-model reads for the header. Kept as its own view so poster/logo
/// option loading and watch-provider updates invalidate this section instead of
/// the whole detail body.
private struct DetailHeaderSection: View {
    let viewModel: DetailViewModel
    let onSynopsisExpand: () -> Void

    var body: some View {
        MediaHeaderView(
            item: viewModel.item,
            themeColor: viewModel.themeColor,
            watchProviders: viewModel.watchProviders,
            onStatusChange: { newState in
                // The model's state setter owns the auto-mark preference and the
                // watch-cycle transition. Doing it again here ignored the preference
                // when it was off and duplicated the mark-all pass when it was on.
                guard newState != .completed else { return }
                if let context = viewModel.item.modelContext {
                    SaveCoordinator.shared.requestSave(context)
                }
                MediaStateService.shared.postMediaStateChanged(itemID: viewModel.item.persistentModelID)
            },
            posterOptions: viewModel.posterOptions,
            hasLoadedPosterOptions: viewModel.hasLoadedPosterOptions,
            isLoadingPosterOptions: viewModel.isLoadingPosterOptions,
            onRequestPosterOptions: { viewModel.fetchPosterOptions() },
            isCustomPoster: viewModel.isCustomPoster,
            onSelectPoster: { url in viewModel.selectPoster(url: url) },
            onResetPoster: { viewModel.resetToDefaultPoster() },
            logoOptions: viewModel.logoOptions,
            hasLoadedLogoOptions: viewModel.hasLoadedLogoOptions,
            isLoadingLogoOptions: viewModel.isLoadingLogoOptions,
            onRequestLogoOptions: { viewModel.fetchTitleLogoIfNeeded() },
            isCustomLogo: viewModel.isCustomLogo,
            onSelectLogo: { url in viewModel.selectLogo(url: url) },
            onResetLogo: { viewModel.resetToDefaultLogo() },
            onMoodChanged: { mood in
                viewModel.item.mood = mood?.rawValue
                if let mood {
                    FeedbackManager.shared.trigger(.moodSelected(mood))
                } else {
                    FeedbackManager.shared.trigger(.moodCleared)
                }
                Task { @MainActor in
                    viewModel.item.commitChange(dirty: [.badge])
                }
            },
            accentColor: viewModel.highContrastAccentColor,
            bgAccentColor: viewModel.luminousAccentColor,
            onSynopsisExpand: onSynopsisExpand,
        )
    }
}

// MARK: - Recommendations Section

/// Owns the recommendation reads (loading flag, results, in-library set, debug
/// traits) so a recommendation fetch landing does not re-evaluate the whole
/// detail body.
private struct DetailRecommendationsSection: View {
    let viewModel: DetailViewModel
    let colorScheme: ColorScheme
    let onSearchActor: ((String) -> Void)?
    let onSelectRecommendation: (MediaSearchResult, String, Bool) -> Void

    var body: some View {
        let recProvider = RecommendationService.currentProvider
        let isRecAvailable = recProvider == .tmdb ? APIClient.shared.isTMDBConfigured : MooreMetricsService.shared.isConfigured
        if isRecAvailable {
            let detailTraits = viewModel.debugSelectedTraits
            let detailTitle: String = {
                if recProvider == .mooremetrics && !detailTraits.isEmpty {
                    return "You Might Also Like  ·  Top traits: \(detailTraits.joined(separator: ", "))"
                }
                return "You Might Also Like"
            }()
            ModularSection(title: detailTitle, icon: "sparkles", color: viewModel.themeColor) {
                if viewModel.isLoadingRecommendations {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Finding recommendations...")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                } else if (recProvider == .tmdb ? viewModel.tmdbRecommendations.isEmpty : viewModel.recommendations.isEmpty) {
                    Button {
                        viewModel.fetchRecommendations()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.stack.badge.sparkles")
                                .font(.system(size: 16))
                            Text("Discover similar shows")
                                .font(AppTheme.Font.caption)
                        }
                        .foregroundStyle(viewModel.themeColor.highContrastAccent(colorScheme: colorScheme))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(viewModel.themeColor.opacity(colorScheme == .dark ? 0.15 : 0.12))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule())
                } else if recProvider == .tmdb {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: AppTheme.Spacing.large) {
                            ForEach(viewModel.tmdbRecommendations) { recItem in
                                let typePrefix = recItem.type == .movie ? "movie" : "tv"
                                let uniqueID = "\(typePrefix)_\(recItem.id)"
                                // Membership resolved once when the results land
                                // (DetailViewModel.resolveRecommendationPresence) —
                                // a fetchCount here ran per card, per body pass.
                                let isPresent = viewModel.inLibraryRecommendationIDs.contains(uniqueID)

                                TrendingPosterCard(item: recItem, isInLibrary: isPresent)
                                    .equatable()
                                    .onTapGesture {
                                        onSelectRecommendation(recItem, uniqueID, isPresent)
                                    }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    RecommendationSectionView(
                        recommendations: viewModel.recommendations,
                        themeColor: viewModel.themeColor
                    ) { showName in
                        onSearchActor?(showName)
                    }
                }
            }
        }
    }
}
