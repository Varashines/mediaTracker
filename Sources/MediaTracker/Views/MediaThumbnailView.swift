import SwiftData
import SwiftUI

@MainActor
struct MediaThumbnailView: View, Equatable {
    enum DisplayMode {
        case grid
        case hero
        case search
    }

    var item: MediaItem?
    let metadata: MediaThumbnailMetadata?
    let result: MediaSearchResult?
    let mode: DisplayMode
    var showTypeBadge: Bool = true
    var isUpcomingSection: Bool = false
    var isContinueWatchingSection: Bool = false
    var isLocalInSearch: Bool = false
    var namespace: Namespace.ID? = nil
    var staggerIndex: Int? = nil
    var disableHover: Bool = false
    var action: (() -> Void)? = nil

    nonisolated static func == (lhs: MediaThumbnailView, rhs: MediaThumbnailView) -> Bool {
        lhs.capturedID == rhs.capturedID &&
        lhs.capturedItemID == rhs.capturedItemID &&
        lhs.capturedTitle == rhs.capturedTitle &&
        lhs.capturedPosterURL == rhs.capturedPosterURL &&
        lhs.capturedType == rhs.capturedType &&
        lhs.capturedState == rhs.capturedState &&
        lhs.capturedProgress == rhs.capturedProgress &&
        lhs.capturedReleaseDate == rhs.capturedReleaseDate &&
        lhs.capturedThemeColorHex == rhs.capturedThemeColorHex &&
        lhs.capturedNextEpisodeLabel == rhs.capturedNextEpisodeLabel &&
        lhs.capturedRuntimeMinutes == rhs.capturedRuntimeMinutes &&
        lhs.capturedWatchProgress == rhs.capturedWatchProgress &&
        lhs.capturedIsUpcoming == rhs.capturedIsUpcoming &&
        lhs.capturedGridBadgeText == rhs.capturedGridBadgeText &&
        lhs.capturedSmartBadgeLabel == rhs.capturedSmartBadgeLabel &&
        lhs.capturedIsSparkleBadge == rhs.capturedIsSparkleBadge &&
        lhs.capturedRemainingCount == rhs.capturedRemainingCount &&
        lhs.capturedNextAiringDate == rhs.capturedNextAiringDate &&
        lhs.capturedDisplayYear == rhs.capturedDisplayYear &&
        lhs.mode == rhs.mode &&
        lhs.showTypeBadge == rhs.showTypeBadge &&
        lhs.isUpcomingSection == rhs.isUpcomingSection &&
        lhs.isContinueWatchingSection == rhs.isContinueWatchingSection &&
        lhs.isLocalInSearch == rhs.isLocalInSearch &&
        lhs.isCompletedInCollection == rhs.isCompletedInCollection &&
        lhs.selectedCollectionID == rhs.selectedCollectionID &&
        lhs.disableHover == rhs.disableHover
    }

    // Captured values for stability during background updates or deletion
    private let capturedID: PersistentIdentifier?
    private let capturedItemID: String
    private let capturedTitle: String
    private let capturedPosterURL: String?
    private let capturedType: MediaType
    private let capturedState: MediaState
    private let capturedProgress: Double?
    private let capturedReleaseDate: Date?
    private let capturedThemeColorHex: String?
    private let capturedNextEpisodeLabel: String?
    private let capturedRuntimeMinutes: Int?
    private let capturedWatchProgress: String?
    private let capturedIsUpcoming: Bool
    private let capturedGridBadgeText: String?
    private let capturedSmartBadgeLabel: String?
    private let capturedIsSparkleBadge: Bool
    private let capturedRemainingCount: Int?
    private let capturedNextAiringDate: Date?
    private let capturedDisplayYear: String?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.isFastScrolling) private var envIsFastScrolling

    /// Fast-scroll is env-only so `Equatable ==` stays metadata-only and
    /// vertical flag flips do not invalidate every visible cell.
    private var effectiveFastScrolling: Bool {
        envIsFastScrolling
    }

    @State private var isHovered = false
    @State private var isAppeared = false
    @State private var isRemoved = false
    @State private var hasStaggerPlayed = false

    // Performance optimization: Status passed from parent to avoid @Query in every thumbnail
    var isCompletedInCollection: Bool = false
    var selectedCollectionID: UUID? = nil

    init(
        item: MediaItem, mode: DisplayMode = .grid, showTypeBadge: Bool = true,
        isUpcomingSection: Bool = false,
        isContinueWatchingSection: Bool = false,
        namespace: Namespace.ID? = nil, staggerIndex: Int? = nil,
        disableHover: Bool = false,
        isCompletedInCollection: Bool = false, selectedCollectionID: UUID? = nil,
        action: (() -> Void)? = nil
    ) {
        self.item = item
        self.metadata = nil
        self.result = nil
        self.mode = mode
        self.showTypeBadge = showTypeBadge
        self.isUpcomingSection = isUpcomingSection
        self.isContinueWatchingSection = isContinueWatchingSection
        self.namespace = namespace
        self.staggerIndex = staggerIndex
        self.disableHover = disableHover
        self.isCompletedInCollection = isCompletedInCollection
        self.selectedCollectionID = selectedCollectionID
        self.action = action

        // IMMEDIATE CAPTURE - This prevents crashes if item is deleted later
        self.capturedID = item.persistentModelID
        self.capturedItemID = item.id
        self.capturedTitle = item.title
        self.capturedPosterURL = item.effectivePosterURL
        self.capturedType = item.type ?? .movie
        self.capturedState = item.state ?? .wishlist
        self.capturedProgress = item.storedProgress
        self.capturedReleaseDate = item.releaseDate
        self.capturedThemeColorHex = item.themeColorHex
        self.capturedNextEpisodeLabel = item.storedNextEpisodeLabel
        self.capturedRuntimeMinutes = item.type == .movie ? item.cachedRuntime : (item.storedNextEpisodeRuntime ?? item.cachedEpisodeRuntime)
        self.capturedWatchProgress = item.storedWatchProgressLabel
        self.capturedIsUpcoming = item.isUpcoming
        self.capturedGridBadgeText = item.badgeText
        self.capturedSmartBadgeLabel = item.storedSmartBadgeLabel
        self.capturedIsSparkleBadge = item.storedSmartBadgeIsSparkle
        self.capturedRemainingCount = item.remainingEpisodesCount
        self.capturedNextAiringDate = item.cachedNextAiringDate
        self.capturedDisplayYear = item.releaseDate.flatMap { Calendar.current.dateComponents([.year], from: $0).year.map { String($0) } }
    }

    init(
        metadata: MediaThumbnailMetadata, mode: DisplayMode = .grid, showTypeBadge: Bool = true,
        isUpcomingSection: Bool = false,
        isContinueWatchingSection: Bool = false,
        namespace: Namespace.ID? = nil, staggerIndex: Int? = nil,
        disableHover: Bool = false,
        isCompletedInCollection: Bool = false, selectedCollectionID: UUID? = nil,
        action: (() -> Void)? = nil
    ) {
        self.item = nil
        self.metadata = metadata
        self.result = nil
        self.mode = mode
        self.showTypeBadge = showTypeBadge
        self.isUpcomingSection = isUpcomingSection
        self.isContinueWatchingSection = isContinueWatchingSection
        self.namespace = namespace
        self.staggerIndex = staggerIndex
        self.disableHover = disableHover
        self.isCompletedInCollection = isCompletedInCollection
        self.selectedCollectionID = selectedCollectionID
        self.action = action

        self.capturedID = metadata.id
        self.capturedItemID = metadata.itemID
        self.capturedTitle = metadata.title
        self.capturedPosterURL = metadata.posterURL
        self.capturedType = metadata.type ?? .movie
        self.capturedState = metadata.state ?? .wishlist
        self.capturedProgress = metadata.progress
        self.capturedReleaseDate = metadata.releaseDate
        self.capturedThemeColorHex = metadata.themeColorHex
        self.capturedNextEpisodeLabel = metadata.nextEpisodeToWatchLabel
        self.capturedRuntimeMinutes = metadata.runtimeMinutes
        self.capturedWatchProgress = metadata.watchProgress
        self.capturedIsUpcoming = metadata.isUpcoming
        self.capturedGridBadgeText = metadata.badgeText
        self.capturedSmartBadgeLabel = metadata.smartBadgeLabel
        self.capturedIsSparkleBadge = metadata.isSparkleBadge
        self.capturedRemainingCount = metadata.remainingCount
        self.capturedNextAiringDate = metadata.nextAiringDate
        self.capturedDisplayYear = metadata.displayYear
    }

    init(result: MediaSearchResult, isLocal: Bool = false, action: @escaping () -> Void) {
        self.item = nil
        self.metadata = nil
        self.result = result
        self.mode = .search
        self.isLocalInSearch = isLocal
        self.action = action
        self.namespace = nil
        self.staggerIndex = nil

        self.capturedID = nil
        self.capturedItemID = ""
        self.capturedTitle = result.title
        self.capturedPosterURL = result.posterURL
        self.capturedType = result.type
        self.capturedState = .wishlist
        self.capturedProgress = 0
        let parsedReleaseDate = result.releaseDate.flatMap { DateUtils.parseDate($0) }
        self.capturedReleaseDate = parsedReleaseDate
        self.capturedThemeColorHex = nil
        self.capturedNextEpisodeLabel = nil
        self.capturedRuntimeMinutes = nil
        self.capturedWatchProgress = nil
        self.capturedIsUpcoming = false
        self.capturedGridBadgeText = nil
        self.capturedSmartBadgeLabel = nil
        self.capturedIsSparkleBadge = false
        self.capturedRemainingCount = nil
        self.capturedNextAiringDate = parsedReleaseDate
        self.capturedDisplayYear = parsedReleaseDate.flatMap { Calendar.current.dateComponents([.year], from: $0).year.map { String($0) } }
    }

    private var width: CGFloat {
        switch mode {
        case .hero: return 200
        default: return 160
        }
    }

    private var height: CGFloat {
        switch mode {
        case .hero: return 300
        default: return 240
        }
    }

    private var title: String { capturedTitle }
    private var posterURL: String? { capturedPosterURL }
    private var type: MediaType { capturedType }
    private var safeState: MediaState { capturedState }

    private var yearLabel: String? { capturedDisplayYear }

    private var isAdded: Bool {
        return (item != nil || capturedID != nil) || isLocalInSearch
    }

    private var nextEpisodeLabel: String? { capturedNextEpisodeLabel }
    private var watchProgress: String? { capturedWatchProgress }
    private var isUpcoming: Bool { capturedIsUpcoming }
    private var gridBadgeText: String? { capturedGridBadgeText }
    private var nextAiringDate: Date? { capturedNextAiringDate }

    private var continueWatchingDetail: String? {
        guard isContinueWatchingSection else { return nil }
        if type == .movie {
            guard let runtime = capturedRuntimeMinutes, runtime > 0 else { return nil }
            let hours = runtime / 60
            let minutes = runtime % 60
            if hours > 0 {
                return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
            }
            return "\(runtime)m"
        }
        return nextEpisodeLabel
    }

    var body: some View {
        Group {
            if !isRemoved {
                if let action = action {
                    Button(action: action) {
                        mainContent
                    }
                    .buttonStyle(.interactive)
                } else {
                    mainContent
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .contextMenu {
            if !isRemoved, let id = capturedID {
                libraryContextMenu(
                    for: id, type: capturedType, state: capturedState, progress: capturedProgress)
            }
        }
        .onDisappear {
            if effectiveFastScrolling, let url = posterURL {
                let targetSize: CGSize = mode == .hero ? .thumbMedium : .thumbSmall
                ImageCache.shared.evictOffscreenImage(forKey: url, targetSize: targetSize)
            }
        }
    }

    private var accessibilityLabel: String {
        var parts = [title]
        parts.append(type.rawValue)

        if isUpcoming, let badge = gridBadgeText {
            parts.append("Releases on \(badge)")
        } else {
            parts.append(safeState.displayName)
            if let progress = watchProgress {
                parts.append(progress)
            }
        }

        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var mainContent: some View {
        let hasNoPoster = (posterURL == nil || posterURL?.isEmpty == true)
        let effectiveHover = isHovered || hasNoPoster

        let posterContent = ZStack(alignment: .center) {
            // 1. Poster Layer
            ThumbnailPosterLayer(
                posterURL: posterURL,
                themeColorHex: item?.themeColorHex ?? capturedThemeColorHex,
                mode: mode,
                type: type,
                isFastScrolling: effectiveFastScrolling,
                width: width,
                height: height
            )

            // 2. Hover Metadata Pills (Floating capsules) — skipped for rows
            // that render their own pinned detail strip.
            if !isUpcomingSection && !isContinueWatchingSection {
                HoverMetadataPills(
                    title: title,
                    year: yearLabel,
                    nextEpisodeLabel: nextEpisodeLabel,
                    nextAiringDate: nextAiringDate,
                    isUpcoming: isUpcoming,
                    isHovered: effectiveHover
                )
                .equatable()
            }

            // Smart Badge (Top Leading) — always present so badges don't flicker
            // in/out on vertical fast-scroll (Recent/Coming Soon/Recently Added).
            // Only the type+check chrome is stripped while fast-scrolling.
            VStack {
                HStack {
                    if !isRemoved {
                        if let item = item, item.modelContext != nil, !item.isDeleted {
                            SmartBadgeView(item: item)
                        } else if let metadata = metadata {
                            SmartBadgeView(metadata: metadata)
                        }
                    }
                    Spacer()
                }
                .if(!AppThemeCoordinator.isReducingVisualEffects) {
                    $0.transition(.scale.combined(with: .opacity))
                     .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: capturedState)
                     .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: capturedGridBadgeText)
                }
                Spacer()
            }
            .padding(8)
            .opacity(isHovered ? 0 : 1)
            .offset(x: isHovered ? -4 : 0, y: isHovered ? -4 : 0)

            // Top Trailing Badges — always present for the same reason as the
            // smart badge above (no pop-in/out when vertical fast-scroll flips).
            if isCompletedInCollection || showTypeBadge {
                VStack {
                    HStack {
                        Spacer()
                        if showTypeBadge {
                            typeBadge
                        }
                        if isCompletedInCollection {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.white)
                                .padding(4)
                                .background(AppTheme.Colors.accent)
                                .clipShape(Circle())
                        }
                    }
                    Spacer()
                }
                .padding(8)
                .opacity(isHovered ? 0 : 1)
                .offset(x: isHovered ? 4 : 0, y: isHovered ? -4 : 0)
            }

            // Bottom Upcoming Row: rest shows a centered countdown pill
            // (relative urgency at a glance); hover crossfades to fresh
            // absolute pills — title above, date left + episode right.
            // Movies have no episode: hover swaps countdown → centered date.
            if isUpcomingSection, let airDate = nextAiringDate {
                // Pause while fast-scrolling; idle countdown only needs minute
                // precision (hover keeps 0.9s for crossfade). Without this gate
                // every upcoming card runs a 900ms timer forever.
                TimelineView(.animation(
                    // No-poster cells keep their metadata visible, but they do
                    // not need the hover countdown cadence forever.
                    minimumInterval: isHovered ? 0.9 : 60,
                    paused: effectiveFastScrolling
                )) { context in
                    let now = context.date
                    VStack(spacing: 8) {
                        Spacer()
                        if effectiveHover {
                            HoverPill(text: title, style: .title)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        HStack(spacing: 6) {
                            if let episode = nextEpisodeLabel {
                                if effectiveHover {
                                    upcomingChip(icon: "calendar", text: upcomingDateLabel(airDate, now: now))
                                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                                    Spacer(minLength: 0)
                                    upcomingChip(icon: nil, text: episode)
                                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                                } else {
                                    Spacer(minLength: 0)
                                    upcomingChip(icon: "hourglass", text: upcomingCountdownLabel(airDate, now: now))
                                        .transition(.opacity)
                                    Spacer(minLength: 0)
                                }
                            } else {
                                Spacer(minLength: 0)
                                upcomingChip(
                                    icon: effectiveHover ? "calendar" : "hourglass",
                                    text: effectiveHover
                                        ? upcomingDateLabel(airDate, now: now)
                                        : upcomingCountdownLabel(airDate, now: now)
                                )
                                .transition(.opacity)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 8)
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: effectiveHover)
            }

            // Continue Watching keeps one useful detail pinned below the poster:
            // the next episode for TV, or runtime for movies. Hover only adds title.
            if let detail = continueWatchingDetail {
                VStack(spacing: 8) {
                    Spacer()
                    if effectiveHover {
                        HoverPill(text: title, style: .title)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    HoverPill(text: detail, style: .meta)
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 8)
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: effectiveHover)
            }
        }

        posterContent
            .overlay {
                if mode == .search {
                    ThumbnailSearchOverlay(
                        isAdded: isAdded,
                        isLocalInSearch: isLocalInSearch,
                        isHovered: isHovered
                    )
                }
            }
        .frame(width: width, height: height)
        .cardHoverChrome(radius: AppTheme.Radius.medium, isHovered: isHovered, suppressEffects: effectiveFastScrolling)
        .opacity(isAppeared ? 1 : 0)
        .scaleEffect(AppThemeCoordinator.isReducingVisualEffects ? 1 : (isHovered ? 1.015 : 1.0))
        // Always attach the animation so hover interpolates; only skip while
        // reducing visual effects (matches HoverScaleEffect / CW backdrop).
        .animation(
            AppThemeCoordinator.isReducingVisualEffects || disableHover
                ? nil : AppTheme.Animation.hoverFade,
            value: isHovered
        )
        .onAppear {
            isAppeared = true
        }
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
        .onHover { hovering in
            guard !disableHover else { return }
            isHovered = hovering
        }
        .onChange(of: effectiveFastScrolling) { _, fast in
            if fast { isHovered = false }
        }
    }

    private func markNextEpisodeAsWatched(for item: MediaItem) {
        // This passive context-menu path deliberately does not trigger a metadata fetch.
        guard case .marked = TrackingCommands.markNextEpisode(item: item) else { return }
        FeedbackManager.shared.trigger(.markWatched)
    }

    private func upcomingChip(icon: String?, text: String) -> some View {
        HoverPill(text: text, icon: icon, style: .meta)
    }

    private func upcomingDateLabel(_ date: Date, now: Date = Date()) -> String {
        if Calendar.current.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month().day())
        }
        return date.formatted(.dateTime.month().day().year())
    }

    /// Relative urgency for the rest state: minute counts under an hour,
    /// fuzzy "in hours" for the rest of the day, day counts beyond.
    private func upcomingCountdownLabel(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return upcomingDateLabel(date, now: now) }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "in \(max(minutes, 1)) min" }
        if minutes < 24 * 60 {
            let hours = minutes / 60
            return hours == 1 ? "in 1 hour" : "in \(hours) hours"
        }
        let days = minutes / (24 * 60)
        if days > 60 { return upcomingDateLabel(date, now: now) }
        return days == 1 ? "in 1 day" : "in \(days) days"
    }

    private var typeBadge: some View {
        return Group {
            switch type {
            case .movie:
                Image(systemName: "film.fill")
            case .tvShow:
                Image(systemName: "tv.fill")
            }
        }
            .font(AppTheme.Icon.small)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .foregroundStyle(.white)
            .background {
                Capsule().fill(Color.black.opacity(colorScheme == .dark ? 0.65 : 0.75))
            }
            .overlay {
                Capsule().stroke(Color.white.opacity(0.2), lineWidth: 0.8)
            }
            .clipShape(Capsule())
            // No compositingGroup/shadow — the type badge is a flat capsule and
            // forcing an offscreen composite per cell is pure scroll cost.
        }

    @ViewBuilder
    private func libraryContextMenu(
        for itemID: PersistentIdentifier, type: MediaType, state: MediaState, progress: Double?
    ) -> some View {
        if let collectionID = selectedCollectionID {
            let itemIDString = capturedItemID
            let isSeenInCollection = isCompletedInCollection

            Section("Collection Actions") {
                Button {
                    Task { @MainActor in
                        let descriptor = FetchDescriptor<MediaCollection>(
                            predicate: #Predicate { $0.id == collectionID })
                        if let collection = try? modelContext.fetch(descriptor).first {
                            if isSeenInCollection {
                                collection.completedItemIDs.removeAll { $0 == itemIDString }
                            } else {
                                collection.completedItemIDs.append(itemIDString)
                            }
                            collection.touch()
                            SaveCoordinator.shared.requestSave(modelContext)
                        }
                        MediaStateService.shared.postMediaStateChanged(itemID: itemID)
                    }
                } label: {
                    Label(
                        isSeenInCollection
                            ? "Mark as Unseen in Collection" : "Mark as Seen in Collection",
                        systemImage: isSeenInCollection ? "circle" : "checkmark.circle.fill")
                }
            }
        }

        Section("Quick Tracking") {
            if type == .tvShow {
                Button {
                    if let item = modelContext.model(for: itemID) as? MediaItem, !item.isDeleted {
                        markNextEpisodeAsWatched(for: item)
                    }
                } label: {
                    Label("Mark Next Episode Watched", systemImage: "play.circle.fill")
                }
            }

            if state != .completed {
                Button {
                    if let item = modelContext.model(for: itemID) as? MediaItem {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            if item.type == .tvShow {
                                item.markLoadedEpisodesAsWatched()
                                let container = modelContext.container
                                let rawID = item.id
                                Task.detached(priority: .userInitiated) {
                                    let svc = EpisodeProgressService.shared(modelContainer: container)
                                    await svc.markAllEpisodesWatched(itemID: rawID)
                                }
                            }
                            item.lastUpdated = Date()
                            item.state = .completed
                        }
                    }
                } label: {
                    Label("Mark as Completed", systemImage: "checkmark.seal.fill")
                }
            }
        }

        Section("Actions") {
            Button("Copy Title") {
                let item = modelContext.model(for: itemID) as? MediaItem
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item?.title ?? "", forType: .string)
                AppErrorState.shared.showToast("Title copied", style: .success)
            }

            AddToCollectionMenu(itemID: itemID)
        }

        Section("Set Status") {
            ForEach(MediaItem.availableStates(for: type, progress: progress), id: \.self) {
                targetState in
                Button(targetState.displayName) {
                    if let item = modelContext.model(for: itemID) as? MediaItem {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            // The state setter performs the badge/searchable cache sync itself.
                            item.state = targetState
                            item.lastUpdated = Date()
                            SaveCoordinator.shared.requestSave(modelContext)
                            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
                        }
                    }
                }
            }
        }

        Button(role: .destructive) {
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                isRemoved = true
                FeedbackManager.shared.trigger(.removeFromLibrary)
            }

            guard let item = modelContext.model(for: itemID) as? MediaItem, !item.isDeleted else { return }
            let snapshotID = item.id
            let itemID = item.persistentModelID
            let network = item.cachedNetwork
            let genres = item.cachedGenres
            let lang = item.cachedLanguage
            let badge = item.storedSmartBadgeLabel
            let providers = item.cachedWatchProviders

            // Soft-delete so the user can undo within the 5s window.
            item.softDelete()
            NotificationManager.shared.cancelNotification(id: snapshotID, type: type)

            // Build the undo closure on the main actor; it captures the PID.
            let undo: @MainActor () -> Void = { [modelContext] in
                guard let live = modelContext.model(for: itemID) as? MediaItem, !live.isDeleted else { return }
                live.restoreFromSoftDelete()
            }

            AppErrorState.shared.showToast(
                "Removed \"\(item.title)\"",
                style: .warning,
                duration: 5,
                undoAction: undo
            )

            // Discovery entity counts are only adjusted after the undo window closes,
            // so an undo within 5s leaves the hub counts intact.
            let container = modelContext.container
            Task.detached(priority: .background) {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { return }
                let context = ModelContext(container)
                if let live = context.model(for: itemID) as? MediaItem, live.isSoftDeleted {
                    let sync = DiscoverySyncService(modelContainer: container)
                    await sync.updateItemDeleted(network: network, genres: genres, language: lang, badge: badge, providers: providers)
                }
            }
        } label: {
            Label("Remove from Library", systemImage: "trash")
        }
    }
}

#Preview("Media Thumbnail - Movie") {
    @Previewable var namespace = Namespace().wrappedValue

    let container = try! ModelContainer(
        for: MediaItem.self, TVShowDetails.self, TVSeason.self, TVEpisode.self, MediaCollection.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let context = container.mainContext
    let item = MediaItem(id: "mt1", title: "The Matrix", overview: "A computer hacker learns about reality", type: .movie)
    item.state = .completed
    context.insert(item)

    return MediaThumbnailView(
        item: item,
        mode: .grid,
        showTypeBadge: true,
        isUpcomingSection: false,
        namespace: namespace,
        isCompletedInCollection: false,
        selectedCollectionID: nil
    )
    .frame(width: 160)
    .modelContainer(container)
}

struct ThumbnailPosterLayer: View {
    let posterURL: String?
    let themeColorHex: String?
    let mode: MediaThumbnailView.DisplayMode
    let type: MediaType
    let isFastScrolling: Bool
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let urlString = posterURL, let url = URL(string: urlString) {
                let baseColor = themeColorHex.flatMap { Color(hex: $0) }
                let targetSize: CGSize = mode == .hero ? .thumbMedium : .thumbSmall

                CachedImage(
                    url: url,
                    targetSize: targetSize,
                    themeColor: baseColor,
                    isFastScrolling: isFastScrolling
                ) {
                    _ in
                } placeholder: {
                    Rectangle().fill(Color.secondary.opacity(0.1))
                        .overlay {
                            Image(systemName: type == .movie ? "film" : "tv")
                                .font(.system(size: mode == .hero ? 36 : 26))
                                .foregroundStyle(Color.secondary.opacity(0.25))
                        }
                }
                .aspectRatio(contentMode: .fill)
                .frame(width: width, height: height)
                .clipped()
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.2))
                    .overlay {
                        Image(systemName: type == .movie ? "film" : "tv")
                            .font(.system(size: mode == .hero ? 40 : 30))
                            .foregroundStyle(AppTheme.Colors.accent)
                    }
                    .frame(width: width, height: height)
            }
        }
    }
}

struct ThumbnailSearchOverlay: View {
    let isAdded: Bool
    let isLocalInSearch: Bool
    let isHovered: Bool

    var body: some View {
        if isAdded {
            ZStack {
                if !isLocalInSearch {
                    Rectangle()
                        .fill(.black.opacity(0.6))

                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.green)
                        Text("In Library")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                    }
                } else if isHovered {
                    Rectangle()
                        .fill(.black.opacity(0.2))
                }
            }
        } else if isHovered {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white)
                        .shadow(radius: 4)
                        .padding(12)
                }
            }
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.4)], startPoint: .top, endPoint: .bottom)
            )
        }
    }
}

private struct AddToCollectionMenu: View {
    @Environment(\.modelContext) private var modelContext
    @Query(filter: #Predicate<MediaCollection> { $0.smartRulesData == nil }, sort: \MediaCollection.name)
    private var collections: [MediaCollection]

    let itemID: PersistentIdentifier

    var body: some View {
        if !collections.isEmpty, let item = modelContext.model(for: itemID) as? MediaItem {
            Menu("Add to Collection") {
                ForEach(collections) { collection in
                    let isIn = item.collections.contains(where: { $0.id == collection.id })
                    Button {
                        if isIn {
                            collection.completedItemIDs.removeAll { $0 == item.id }
                            item.collections.removeAll(where: { $0.id == collection.id })
                        } else {
                            item.collections.append(collection)
                        }
                        collection.touch()
                        SaveCoordinator.shared.requestSave(modelContext)
                    } label: {
                        Label(collection.name,
                              systemImage: isIn ? "checkmark.circle.fill" : "plus.circle")
                    }
                }
            }
        }
    }
}
