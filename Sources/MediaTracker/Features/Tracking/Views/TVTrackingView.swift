import SwiftData
import SwiftUI

struct TVTrackingView: View {
    @Bindable var tvDetails: TVShowDetails
    var themeColor: Color
    var isRefreshing: Bool = false
    var onWatchedToggle: () -> Void
    var onSeasonSelected: ((TVSeason) -> Void)? = nil
    var onSeasonCompleted: (() -> Void)? = nil
    @Binding var selectedSeasonNumber: Int?
    @Environment(\.colorScheme) private var colorScheme

    @State private var previousSeasonComplete = false
    @State private var sortedSeasons: [TVSeason] = []
    @State private var showCompletedEpisodes = false
    /// Cached so body doesn't scan tvDetails.seasons.first every eval.
    @State private var selectedSeasonCompleteCache = false

    private var allSeasonsWatched: Bool {
        let nonZero = sortedSeasons.filter { $0.seasonNumber > 0 }
        return !nonZero.isEmpty && nonZero.allSatisfy { $0.totalEpisodesCount > 0 && $0.watchedEpisodesCount == $0.totalEpisodesCount }
    }

    private var selectedSeasonIsComplete: Bool { selectedSeasonCompleteCache }

    private func recomputeSelectedSeasonComplete() {
        guard let selectedNumber = selectedSeasonNumber,
              let season = tvDetails.seasons.first(where: { $0.seasonNumber == selectedNumber }),
              season.totalEpisodesCount > 0 else {
            selectedSeasonCompleteCache = false
            return
        }
        selectedSeasonCompleteCache = season.watchedEpisodesCount == season.totalEpisodesCount
    }

    private func updateSortedSeasons() {
        sortedSeasons = tvDetails.seasons
            .liveModels
            .sorted(by: { $0.seasonNumber < $1.seasonNumber })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {

            if tvDetails.seasons.isEmpty {
                ContentUnavailableView {
                    Label("No season data", systemImage: "tv.slash")
                } description: {
                    Text("Season information hasn't been loaded yet.")
                } actions: {
                    Button("Fetch Seasons") {
                        if let item = tvDetails.item {
                            let tmdbString = item.id.split(separator: "_").last ?? ""
                            if Int(tmdbString) != nil, let modelContext = tvDetails.modelContext {
                                Task {
                                    let backgroundService = BackgroundDataService(modelContainer: modelContext.container)
                                    _ = await backgroundService.refreshSingleItem(id: item.id, force: true)
                                }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                // Horizontal Season Selector
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: AppTheme.Spacing.small) {
                        ForEach(sortedSeasons, id: \.seasonNumber) { season in
                            SeasonTab(
                                season: season,
                                isSelected: selectedSeasonNumber == season.seasonNumber,
                                themeColor: themeColor
                             ) {
                                 AppTheme.Animation.with(AppTheme.Animation.easeInOut) {
                                     showCompletedEpisodes = true
                                     selectedSeasonNumber = season.seasonNumber
                                 }
                                 onSeasonSelected?(season)
                             }
                        }
                    }
                    .padding(.horizontal, AppTheme.Spacing.micro)
                    .padding(.vertical, AppTheme.Spacing.micro)
                }
                .scrollBounceBehavior(.basedOnSize)

                // Focused Episode Grid
                if allSeasonsWatched && !showCompletedEpisodes {
                    VStack(spacing: AppTheme.Spacing.small) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(AppTheme.Font.title2)
                            .foregroundStyle(Color.semanticGreen(for: colorScheme))
                        Text("All episodes watched")
                            .font(AppTheme.Font.bodyBold)
                        Button("Show Episodes") {
                            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                showCompletedEpisodes = true
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, AppTheme.Spacing.large)
                    .background(AppTheme.Colors.surfaceGhost(for: colorScheme), in: RoundedRectangle(cornerRadius: AppTheme.Radius.card))
                } else if let selectedNumber = selectedSeasonNumber,
                    let selectedSeason = tvDetails.seasons.first(where: {
                        $0.seasonNumber == selectedNumber
                    })
                {
                    let isSingle = sortedSeasons.filter { $0.seasonNumber > 0 }.count <= 1
                    SeasonSection(
                        season: selectedSeason, themeColor: themeColor,
                        isSingleSeason: isSingle,
                        isRefreshing: isRefreshing,
                        onWatchedToggle: onWatchedToggle,
                        onSeasonSelected: onSeasonSelected
                    )
                    .id(selectedNumber)
                    .transition(.opacity)
                    .onAppear {
                        autoFetchIfNeeded(season: selectedSeason)
                    }
                    .onChange(of: selectedNumber) { _, _ in
                        autoFetchIfNeeded(season: selectedSeason)
                    }
                }
            }
        }
        .onAppear {
            updateSortedSeasons()
            refreshSeasonSelection()
            recomputeSelectedSeasonComplete()
            if allSeasonsWatched { showCompletedEpisodes = false }
        }
        .onChange(of: tvDetails.seasons.count) { _, _ in
            refreshSeasonSelection()
            updateSortedSeasons()
            recomputeSelectedSeasonComplete()
        }
        .onChange(of: selectedSeasonNumber) { _, _ in
            recomputeSelectedSeasonComplete()
        }
        .onChange(of: tvDetails.item?.lastUpdated) { _, _ in
            refreshSeasonSelection()
            recomputeSelectedSeasonComplete()
        }
        .onChange(of: selectedSeasonIsComplete) { _, isNowComplete in
            if isNowComplete && !previousSeasonComplete {
                onSeasonCompleted?()
            }
            previousSeasonComplete = isNowComplete
        }
        .onChange(of: allSeasonsWatched) { _, nowCompleted in
            if nowCompleted {
                showCompletedEpisodes = false
            }
        }
    }

    private func autoFetchIfNeeded(season: TVSeason) {
        if season.episodeCount > 0 && season.episodes.count < season.episodeCount
            && !isRefreshing
        {
            onSeasonSelected?(season)
        }
    }

    private func refreshSeasonSelection() {
        let currentSeason = tvDetails.seasons.first(where: {
            $0.seasonNumber == selectedSeasonNumber
        })
        if selectedSeasonNumber == nil || (currentSeason?.totalEpisodesCount == 0) {
            selectInitialSeason()
        }
    }

    private func selectInitialSeason() {
        let activeSeasons = sortedSeasons.filter { $0.seasonNumber > 0 }

        // For completed shows, pick the last season and collapse the grid
        if allSeasonsWatched, let lastActive = activeSeasons.last {
            selectedSeasonNumber = lastActive.seasonNumber
            onSeasonSelected?(lastActive)
            return
        }

        if let firstUnwatched = activeSeasons.first(where: { season in
            season.watchedEpisodesCount < season.totalEpisodesCount
        }) {
            selectedSeasonNumber = firstUnwatched.seasonNumber
            onSeasonSelected?(firstUnwatched)
            return
        }

        // 2. If all non-zero seasons are watched, pick the last non-zero season
        if let lastActive = activeSeasons.last {
            selectedSeasonNumber = lastActive.seasonNumber
            onSeasonSelected?(lastActive)
            return
        }

        // 3. Fallback to Specials (Season 0) only if it's the only one available
        if let specials = sortedSeasons.first(where: { $0.seasonNumber == 0 }) {
            selectedSeasonNumber = 0
            onSeasonSelected?(specials)
        }
    }

}

private struct SeasonTab: View {
    let season: TVSeason
    let isSelected: Bool
    let themeColor: Color
    let action: () -> Void

    @Environment(\.colorScheme) var colorScheme

    private var progress: Double {
        let total = season.totalEpisodesCount
        guard total > 0 else { return 0 }
        let watched = season.watchedEpisodesCount
        return Double(watched) / Double(total)
    }

    private var isFullyWatched: Bool {
        progress >= 1.0
    }

    var body: some View {
        Button(action: action) {
            let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
            let green = Color.semanticGreen(for: colorScheme)
            
            HStack(spacing: 8) {
                Text(season.name.isEmpty ? "Season \(season.seasonNumber)" : season.name)
                    .font(isSelected ? AppTheme.Font.bodyBold : AppTheme.Font.body)

                if season.totalEpisodesCount > 0 {
                    if isFullyWatched {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(green)
                    } else if progress > 0 {
                        HStack(spacing: 4) {
                            // Circular micro ring
                            ZStack {
                                Circle()
                                    .stroke(isSelected ? accent.opacity(0.3) : Color.primary.opacity(0.12), lineWidth: 2)
                                Circle()
                                    .trim(from: 0.0, to: CGFloat(progress))
                                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                            }
                            .frame(width: 10, height: 10)

                            if isSelected {
                                Text("\(season.watchedEpisodesCount)/\(season.totalEpisodesCount)")
                                    .font(AppTheme.Font.caption2.monospacedDigit())
                                    .foregroundStyle(accent)
                            }
                        }
                    } else if isSelected {
                        Text("0/\(season.totalEpisodesCount)")
                            .font(AppTheme.Font.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, AppTheme.Spacing.medium)
            .padding(.vertical, AppTheme.Spacing.tiny)
            .background {
                Capsule()
                    .fill(
                        isSelected
                            ? accent.opacity(colorScheme == .dark ? 0.20 : 0.14)
                            : AppTheme.Colors.surfaceGhost(for: colorScheme)
                    )
            }
            .overlay {
                Capsule()
                    .stroke(
                        isSelected ? accent.opacity(colorScheme == .dark ? 0.45 : 0.35) : AppTheme.Colors.strokeDefault(for: colorScheme),
                        lineWidth: isSelected ? 1.2 : 0.5
                    )
            }
            .foregroundStyle(isSelected ? (colorScheme == .dark ? .white : accent) : .secondary)
            .contentShape(Capsule())
            .accessibilityLabel("\(season.name.isEmpty ? "Season \(season.seasonNumber)" : season.name), \(Int(progress * 100))% watched")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .hoverScaled(.subtle)
    }
}

private struct SeasonSection: View {
    @Bindable var season: TVSeason
    var themeColor: Color
    var isSingleSeason: Bool = false
    var isRefreshing: Bool = false
    var onWatchedToggle: () -> Void
    var onSeasonSelected: ((TVSeason) -> Void)? = nil
    @Environment(\.colorScheme) var colorScheme
    @State private var selectedRangeStart: Int = 1
    @State private var showTastePopover = false
    @State private var showResetConfirmation = false
    @State private var showBulkDatePicker = false
    @State private var bulkWatchDate = Date()

    @State private var cachedSortedEpisodes: [TVEpisode] = []
    @State private var cachedEpisodeRanges: [ClosedRange<Int>] = []
    @State private var cachedShowRangePills: Bool = false

    private let episodesPerRange = 10
    private let rangeThreshold = 15

    private let columns = [
                GridItem(.adaptive(minimum: 150, maximum: 190), spacing: AppTheme.Spacing.small)
    ]

    private var isAllWatched: Bool {
        season.totalEpisodesCount > 0 && season.watchedEpisodesCount == season.totalEpisodesCount
    }

    /// Whether the season supports per-season taste (not specials, not a
    /// single-season show).
    private var canRateSeason: Bool {
        season.seasonNumber > 0 && !isSingleSeason
    }

    /// Effective taste for this season: the manual override if set, else the
    /// show's overall taste — inherited only for fully watched seasons.
    private var effectiveSeasonTaste: TasteValue? {
        let raw = TasteMath.effectiveSeasonTasteRaw(
            override: season.tasteOverrideRaw,
            isFullyWatched: season.isFullyWatched,
            showTaste: season.tvShowDetails?.item?.tasteValue
        )
        return raw.flatMap(TasteValue.init(rawValue:))
    }

    /// SF symbol reflecting the effective taste (nil when unset).
    private var effectiveTasteIcon: String? {
        guard let taste = effectiveSeasonTaste else { return nil }
        switch taste {
        case .love: return "heart.fill"
        case .like: return "hand.thumbsup.fill"
        case .dislike: return "hand.thumbsdown.fill"
        case .none: return nil
        }
    }

    /// Fill color for the season title, reflecting the effective taste.
    private var seasonTasteColor: Color {
        guard let taste = effectiveSeasonTaste else { return .primary }
        switch taste {
        case .love: return .red
        case .like: return .blue
        case .dislike: return .gray
        case .none: return .primary
        }
    }

    private var filteredEpisodes: [TVEpisode] {
        if !cachedShowRangePills {
            return cachedSortedEpisodes
        }
        guard let range = cachedEpisodeRanges.first(where: { $0.lowerBound == selectedRangeStart }) else {
            return cachedSortedEpisodes
        }
        return cachedSortedEpisodes.filter { range.contains($0.episodeNumber) }
    }

    private func defaultRangeStart() -> Int {
        if let firstUnwatched = cachedSortedEpisodes.first(where: { !$0.isWatched }) {
            let epNum = firstUnwatched.episodeNumber
            for range in cachedEpisodeRanges {
                if range.contains(epNum) {
                    return range.lowerBound
                }
            }
        }
        return 1
    }

    private func updateCachedData() {
        let sorted = season.episodes.liveModels.sorted(by: { $0.episodeNumber < $1.episodeNumber })
        cachedSortedEpisodes = sorted

        guard !sorted.isEmpty else {
            cachedEpisodeRanges = []
            cachedShowRangePills = false
            return
        }

        let showPills = sorted.count > rangeThreshold
        cachedShowRangePills = showPills

        if showPills {
            let firstEp = sorted.first!.episodeNumber
            let lastEp = sorted.last!.episodeNumber
            var ranges: [ClosedRange<Int>] = []
            var start = firstEp
            while start <= lastEp {
                let end = min(start + episodesPerRange - 1, lastEp)
                ranges.append(start...end)
                start = end + 1
            }
            if ranges.count >= 2 {
                let last = ranges[ranges.count - 1]
                let prev = ranges[ranges.count - 2]
                if last.count <= 1 {
                    ranges[ranges.count - 2] = prev.lowerBound...last.upperBound
                    ranges.removeLast()
                }
            }
            cachedEpisodeRanges = ranges
        } else {
            cachedEpisodeRanges = []
        }
    }

    var body: some View {
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 16) {
            // Compact single-line header
            HStack(alignment: .center, spacing: AppTheme.Spacing.tiny) {
                // Season title doubles as the hover-popover taste control
                // (hidden for Season 0 / single-season shows).
                // Click to rate — hover-open triggered accidentally just by
                // crossing the season title with the pointer.
                Button {
                    guard canRateSeason else { return }
                    showTastePopover.toggle()
                } label: {
                    HStack(spacing: AppTheme.Spacing.tiny) {
                        if let icon = effectiveTasteIcon {
                            Image(systemName: icon)
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.white)
                                .frame(width: 16, height: 16)
                                .background(Circle().fill(seasonTasteColor))
                        }
                        Text(season.name.isEmpty ? "Season \(season.seasonNumber)" : season.name)
                            .font(AppTheme.Font.title3)
                            .foregroundStyle(seasonTasteColor)
                    }
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showTastePopover, arrowEdge: .bottom) {
                    seasonTastePopover
                }
                .help(canRateSeason ? "Rate this season" : "")
                .disabled(!canRateSeason)

                if let date = season.airDate, let parsed = DateUtils.parseDate(date) {
                    Text(parsed.formatted(.dateTime.year()))
                        .font(AppTheme.Font.subtitle)
                        .foregroundStyle(.tertiary)
                }

                if season.episodeCount > 0 {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(season.episodeCount) EPISODES")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.secondary)
                        .kerning(1.2)
                }

                if cachedShowRangePills {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(cachedEpisodeRanges.indices, id: \.self) { index in
                                let range = cachedEpisodeRanges[index]
                                let rangeStart = range.lowerBound
                                let rangeEnd = range.upperBound
                                let isSelected = selectedRangeStart == rangeStart

                                Button {
                                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                        selectedRangeStart = rangeStart
                                    }
                                } label: {
                                    Text("\(rangeStart)-\(rangeEnd)")
                                        .font(.system(size: 12, weight: isSelected ? .bold : .medium, design: .rounded))
                                        .padding(.horizontal, AppTheme.Spacing.small)
                                        .padding(.vertical, AppTheme.Spacing.tiny)
                                        .foregroundStyle(isSelected ? accent : .secondary)
                                        .background(
                                            Capsule()
                                                .fill(isSelected ? accent.opacity(0.12) : Color.primary.opacity(0.04))
                                        )
                                        .overlay(
                                            Capsule()
                                                .stroke(isSelected ? accent.opacity(0.25) : .clear, lineWidth: 0.5)
                                        )
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .hoverScaled(.subtle)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()

                if season.watchedEpisodesCount > 0 {
                    Button {
                        bulkWatchDate = season.episodes.liveModels.compactMap({ $0.watchedDate ?? $0.lastWatchedDate }).first ?? Date()
                        showBulkDatePicker.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "calendar")
                            Text("Set Dates")
                        }
                        .font(AppTheme.Font.caption)
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.tiny)
                        .background(accent.opacity(colorScheme == .dark ? 0.12 : 0.08))
                        .foregroundStyle(accent)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(accent.opacity(colorScheme == .dark ? 0.25 : 0.18), lineWidth: 0.8)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverScaled(.subtle)
                    .help("Set watch date for all watched episodes in this season")
                    .popover(isPresented: $showBulkDatePicker) {
                        bulkDatePickerPopover
                    }
                }

                Button {
                    if isAllWatched {
                        showResetConfirmation = true
                    } else {
                        toggleSeasonWatchedStatus()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(
                            systemName: isAllWatched
                                ? "arrow.counterclockwise" : "checkmark.seal.fill")
                        Text(isAllWatched ? "Reset" : "Mark All")
                    }
                    .font(AppTheme.Font.caption)
                    .padding(.horizontal, AppTheme.Spacing.small)
                    .padding(.vertical, AppTheme.Spacing.tiny)
                    .background(
                        isAllWatched
                            ? accent.opacity(colorScheme == .dark ? 0.1 : 0.05)
                            : accent.opacity(colorScheme == .dark ? 0.18 : 0.14)
                    )
                    .foregroundStyle(isAllWatched ? .secondary : accent)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(
                                isAllWatched ? Color.clear : accent.opacity(colorScheme == .dark ? 0.35 : 0.25),
                                lineWidth: 0.8
                            )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(season.totalEpisodesCount == 0)
                .hoverScaled(.subtle)
            }
            .padding(.horizontal, AppTheme.Spacing.micro)

            if season.totalEpisodesCount == 0 {
                VStack(spacing: 16) {
                    Image(systemName: "sparkles.tv")
                        .font(AppTheme.Font.title2)
                        .foregroundStyle(.tertiary)

                    VStack(spacing: 2) {
                        Text("No episodes loaded")
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(.secondary)

                        if season.episodeCount > 0 {
                            Text("\(season.episodeCount) episodes available")
                                .font(AppTheme.Font.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if season.episodeCount > 0 {
                        Button {
                            onSeasonSelected?(season)
                        } label: {
                            if isRefreshing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Fetch Episodes", systemImage: "arrow.down.circle.fill")
                                    .font(AppTheme.Font.bodyBold)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(isRefreshing)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, AppTheme.Spacing.large)
            } else {
                LazyVGrid(columns: columns, spacing: AppTheme.Spacing.small) {
                    ForEach(
                        filteredEpisodes,
                        id: \.persistentModelID
                    ) { ep in
                        EpisodeCube(
                            episode: ep,
                            themeColor: themeColor,
                            onToggle: {
                                onWatchedToggle()
                            },
                            onMarkUpTo: { targetEp in
                                markWatchedUpTo(targetEp)
                            }
                        )
                    }
                }
            }
        }
        .onAppear {
            updateCachedData()
            if cachedShowRangePills && selectedRangeStart == 1 {
                selectedRangeStart = defaultRangeStart()
            }
        }
        .onChange(of: season.episodes.count) { _, _ in
            updateCachedData()
        }
        .onChange(of: season.watchedEpisodesCount) { _, _ in
            updateCachedData()
        }
        .onChange(of: season.seasonNumber) { _, _ in
            // Reuse this view instance across seasons (no .id recreate), so refresh
            // the cached episodes and the range selection when the season changes —
            // centering on the first unwatched episode, not always episode 1.
            updateCachedData()
            selectedRangeStart = defaultRangeStart()
        }
        .confirmationDialog("Reset Season Progress?", isPresented: $showResetConfirmation) {
            Button("Reset \(season.totalEpisodesCount) Episodes", role: .destructive) {
                toggleSeasonWatchedStatus()
            }
        } message: {
            Text("All episodes in this season will be marked unwatched. This doesn't affect your ratings or taste profile.")
        }
    }

    private func markWatchedUpTo(_ targetEpisode: TVEpisode) {
        let liveEpisodes = season.episodes.liveModels.sorted { $0.episodeNumber < $1.episodeNumber }
        let now = Date()
        var updatedEpisodes: [TVEpisode] = []
        for ep in liveEpisodes where ep.episodeNumber <= targetEpisode.episodeNumber {
            if !ep.isWatched {
                ep.markWatched(true, recordHistory: false)
                updatedEpisodes.append(ep)
            }
        }
        guard !updatedEpisodes.isEmpty else { return }
        onWatchedToggle()
        FeedbackManager.shared.trigger(.markWatched)
        AppErrorState.shared.showToast("Marked up to Episode \(targetEpisode.episodeNumber) watched", style: .success)

        let mediaID = season.tvShowDetails?.item?.id
        let mutations = updatedEpisodes.map { ep in
            let epID = ep.uniqueID ?? "\(mediaID ?? "tv")_\(ep.seasonNumber)_\(ep.episodeNumber)"
            return (episodeID: epID, watchedAt: now, runtimeMinutes: ep.runtime, isWatched: true)
        }

        Task { @MainActor in
            if let context = season.modelContext, let mediaID {
                WatchHistoryCoordinator.batchRecordEpisodeMutations(
                    mediaID: mediaID,
                    mutations: mutations,
                    context: context
                )
            }
            season.tvShowDetails?.recalculateCachedProperties(triggerSync: true, userEditedWatchState: true)
            if let context = season.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = season.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
        }
    }

    private func toggleSeasonWatchedStatus() {
        let targetStatus = !isAllWatched
        let now = Date()
        // Defensive: skip deleted/detached episodes during concurrent merges
        let liveEpisodes = season.episodes.liveModels
        var changedEpisodes: [TVEpisode] = []
        for episode in liveEpisodes where episode.isWatched != targetStatus {
            episode.markWatched(targetStatus, recordHistory: false)
            changedEpisodes.append(episode)
        }
        onWatchedToggle()

        FeedbackManager.shared.trigger(targetStatus ? .markWatched : .stateChange)
        AppErrorState.shared.showToast(
            targetStatus
                ? "Marked \(changedEpisodes.count) episodes watched"
                : "Reset \(changedEpisodes.count) episodes",
            style: targetStatus ? .success : .info
        )

        let mediaID = season.tvShowDetails?.item?.id
        let mutations = changedEpisodes.map { ep in
            let epID = ep.uniqueID ?? "\(mediaID ?? "tv")_\(ep.seasonNumber)_\(ep.episodeNumber)"
            return (episodeID: epID, watchedAt: now, runtimeMinutes: ep.runtime, isWatched: targetStatus)
        }

        Task { @MainActor in
            if let context = season.modelContext, let mediaID {
                WatchHistoryCoordinator.batchRecordEpisodeMutations(
                    mediaID: mediaID,
                    mutations: mutations,
                    context: context
                )
            }
            season.tvShowDetails?.recalculateCachedProperties(triggerSync: true, userEditedWatchState: true)
            if let context = season.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = season.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
        }
    }

    private func setSeasonTaste(_ val: TasteValue) {
        guard season.modelContext != nil else { return }
        season.tasteOverride = val
        FeedbackManager.shared.trigger(.click)
        AppErrorState.shared.showToast("Season rated \(val.rawValue)", style: .success)
        invalidateTasteCaches()
    }

    private func invalidateTasteCaches() {
        Task { @MainActor in
            if let context = season.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = season.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
            MediaStateService.shared.postTasteChanged()
        }
    }

    private var seasonTastePopover: some View {
        HStack(spacing: AppTheme.Spacing.small) {
            tasteIconButton(.love, icon: "heart", color: .red)
            tasteIconButton(.like, icon: "hand.thumbsup", color: .blue)
            tasteIconButton(.dislike, icon: "hand.thumbsdown", color: .gray)
        }
        .padding(AppTheme.Spacing.small)
    }

    private func applyBulkWatchDate(_ date: Date) {
        let liveWatched = season.episodes.liveModels.filter(\.isWatched)
        guard !liveWatched.isEmpty else { return }
        let mediaID = season.tvShowDetails?.item?.id
        let context = season.modelContext

        var episodePayloads: [(episodeID: String, runtimeMinutes: Int?)] = []
        for ep in liveWatched {
            ep.watchedDate = date
            ep.lastWatchedDate = date
            let epID = ep.uniqueID ?? "\(mediaID ?? "tv")_\(ep.seasonNumber)_\(ep.episodeNumber)"
            episodePayloads.append((episodeID: epID, runtimeMinutes: ep.runtime))
        }

        if let context, let mediaID {
            WatchHistoryCoordinator.updateEpisodeWatchDates(
                mediaID: mediaID,
                episodes: episodePayloads,
                watchedAt: date,
                context: context
            )
        }

        onWatchedToggle()
        FeedbackManager.shared.trigger(.markWatched)
        AppErrorState.shared.showToast("Updated watch dates for \(liveWatched.count) episodes", style: .success)

        Task { @MainActor in
            season.tvShowDetails?.recalculateCachedProperties(triggerSync: true, userEditedWatchState: true)
            if let context = season.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            let itemID = season.tvShowDetails?.item?.persistentModelID
            MediaStateService.shared.postMediaStateChanged(itemID: itemID)
        }
    }

    @ViewBuilder
    private var bulkDatePickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set Season Watch Date")
                .font(AppTheme.Font.bodyBold)
                .foregroundStyle(.primary)

            Text("Applies to all \(season.watchedEpisodesCount) watched episodes")
                .font(AppTheme.Font.caption2)
                .foregroundStyle(.secondary)

            DatePicker(
                "Watch Date",
                selection: $bulkWatchDate,
                displayedComponents: [.date]
            )
            .datePickerStyle(.graphical)
            .labelsHidden()

            HStack {
                Button("Today") {
                    bulkWatchDate = Date()
                    applyBulkWatchDate(bulkWatchDate)
                    showBulkDatePicker = false
                }
                .buttonStyle(.plain)
                .font(AppTheme.Font.caption2)
                .frame(minHeight: 44)
                .contentShape(Rectangle())

                Spacer()

                Button("Save") {
                    applyBulkWatchDate(bulkWatchDate)
                    showBulkDatePicker = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(AppTheme.Spacing.medium)
        .frame(width: 260)
    }

    private func tasteIconButton(_ value: TasteValue, icon: String, color: Color) -> some View {
        let isSelected = effectiveSeasonTaste == value
        return Button {
            setSeasonTaste(value)
            showTastePopover = false
        } label: {
            Image(systemName: isSelected ? "\(icon).fill" : icon)
                .font(AppTheme.Font.title3)
                .frame(width: 34, height: 34)
                .foregroundStyle(isSelected ? .white : .secondary)
                .background(Circle().fill(isSelected ? color : Color.primary.opacity(0.06)))
                .overlay(Circle().stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(value.rawValue)
        .accessibilityLabel("Rate this season \(value.rawValue.lowercased())")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Episode Cube

private struct EpisodeCube: View {
    @Bindable var episode: TVEpisode
    var themeColor: Color
    var onToggle: () -> Void
    var onMarkUpTo: ((TVEpisode) -> Void)? = nil
    @Environment(\.colorScheme) var colorScheme

    @State private var showingOverview = false
    @State private var isHovering = false
    @State private var showingDatePicker = false
    @State private var showingShareSheet = false
    @State private var customWatchDate: Date = Date()
    private let cachedDateString: String

    init(episode: TVEpisode, themeColor: Color, onToggle: @escaping () -> Void, onMarkUpTo: ((TVEpisode) -> Void)? = nil) {
        _episode = Bindable(wrappedValue: episode)
        self.themeColor = themeColor
        self.onToggle = onToggle
        self.onMarkUpTo = onMarkUpTo
        if let date = episode.airDateAsDate {
            let d = date.formatted(.dateTime.day())
            let m = date.formatted(.dateTime.month(.abbreviated))
            let y = date.formatted(.dateTime.year(.twoDigits))
            self.cachedDateString = "\(d) \(m) '\(y)"
        } else {
            self.cachedDateString = ""
        }
    }

    private func toggleWatched() {
        TrackingCommands.toggleEpisode(episode) {
            onToggle()
        }
        FeedbackManager.shared.trigger(episode.isWatched ? .markWatched : .unmarkWatched)
    }

    private func saveWatchDate(_ date: Date) {
        TrackingCommands.updateWatchDate(date, for: episode)
    }

    /// Close the info popover first; presenting a sheet while a popover is
    /// still dismissing on macOS leaves the sheet detached from its window.
    private func prepareShare() {
        showingOverview = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            showingShareSheet = true
        }
    }

    var body: some View {
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
        let green = Color.semanticGreen(for: colorScheme)
        // Same info glyph everywhere. Blue marks the one with no blurb: the
        // action becomes Share instead of an info popover.
        let shareColor = Color.blue
        ZStack(alignment: .bottomTrailing) {
            Button {
                toggleWatched()
            } label: {
                HStack(spacing: 0) {
                    // Left accent bar
                    RoundedRectangle(cornerRadius: AppTheme.Radius.micro, style: .continuous)
                        .fill(episode.isWatched ? green : Color.blue)
                        .frame(width: 3.5)
                        .padding(.vertical, AppTheme.Spacing.grid)

                    VStack(alignment: .leading, spacing: 0) {
                        // Episode number
                        Text(String(format: "%02d", episode.episodeNumber))
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(episode.isWatched ? .secondary : .primary)

                        Spacer(minLength: 4)

                        // Title
                        Text(
                            episode.name.isEmpty ? "Episode \(episode.episodeNumber)" : episode.name
                        )
                        .font(AppTheme.Font.caption)
                        .lineLimit(2)
                        .foregroundStyle(episode.isWatched ? .secondary : .primary)

                        Spacer(minLength: 6)

                        // Metadata + Info button
                        HStack {
                            if !cachedDateString.isEmpty {
                                Text(cachedDateString)
                                    .foregroundStyle(.secondary.opacity(0.6))
                            }

                            Spacer()

                            HStack(spacing: 5) {
                                if let runtime = episode.runtime, runtime > 0 {
                                    Text(DateUtils.formatRuntime(runtime))
                                        .foregroundStyle(.secondary.opacity(0.4))
                                }

                                // Reserve the action button's corner for every
                                // episode: info or share always occupies it now.
                                Color.clear
                                    .frame(width: 20, height: 20)
                            }
                        }
                        .font(AppTheme.Font.caption2)
                        .padding(.top, AppTheme.Spacing.micro)
                    }
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.grid)
                }
                .frame(maxWidth: .infinity, minHeight: 110)
                .background {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                        .fill(AppTheme.Colors.surfaceGhost(for: colorScheme))
                        .overlay {
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .fill(episode.isWatched ? green.opacity(0.12) : Color.blue.opacity(0.05))
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                        .stroke(
                            episode.isWatched
                                ? green.opacity(0.3)
                                : (isHovering
                                    ? accent.opacity(0.25)
                                    : AppTheme.Colors.strokeDefault(for: colorScheme)),
                            lineWidth: 0.6
                        )
                }
                .shadow(
                    color: isHovering ? AppTheme.Shadow.elevated.color : .clear,
                    radius: isHovering ? AppTheme.Shadow.elevated.radius : 0,
                    x: isHovering ? AppTheme.Shadow.elevated.x : 0,
                    y: isHovering ? AppTheme.Shadow.elevated.y : 0
                )
            }
            .buttonStyle(.interactive(feedback: nil))
            .accessibilityLabel("Episode \(episode.episodeNumber), \(episode.name.isEmpty ? "Episode \(episode.episodeNumber)" : episode.name), \(episode.isWatched ? "watched" : "not watched")")
            .accessibilityHint("Double tap to toggle watched")
            .onHover { hovering in
                AppTheme.Animation.with(AppTheme.Animation.easeInOut) { isHovering = hovering }
            }
            .contextMenu {
                Button {
                    toggleWatched()
                } label: {
                    Label(episode.isWatched ? "Mark Unwatched" : "Mark Watched", systemImage: episode.isWatched ? "circle" : "checkmark.circle")
                }

                if !episode.isWatched, let onMarkUpTo {
                    Button {
                        onMarkUpTo(episode)
                    } label: {
                        Label("Mark Watched Up To Episode \(episode.episodeNumber)", systemImage: "checkmark.circle.badge.questionmark")
                    }
                }

                if episode.isWatched {
                    Button {
                        customWatchDate = episode.watchedDate ?? episode.lastWatchedDate ?? Date()
                        showingDatePicker = true
                    } label: {
                        Label("Edit Watch Date...", systemImage: "calendar")
                    }
                }

                Divider()

                Button {
                    prepareShare()
                } label: {
                    Label("Share Episode…", systemImage: "square.and.arrow.up")
                }
            }
            .popover(isPresented: $showingDatePicker) {
                datePickerPopover
            }

            Group {
                if !episode.overview.isEmpty {
                    Button {
                        showingOverview.toggle()
                    } label: {
                        Image(systemName: "info.circle.fill")
                            .font(AppTheme.Font.caption2)
                            .foregroundStyle(
                                accent.opacity(showingOverview ? 1.0 : 0.3)
                            )
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About this episode")
                    .popover(isPresented: $showingOverview) {
                        popoverContent
                    }
                } else {
                    // Same glyph and size, different destination: the blue info
                    // button opens the share sheet for an episode with no blurb.
                    Button {
                        showingShareSheet = true
                    } label: {
                        Image(systemName: "info.circle.fill")
                            .font(AppTheme.Font.caption2)
                            .foregroundStyle(shareColor)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share episode")
                    .accessibilityHint("Opens the share sheet")
                    .help("Share episode")
                }
            }
            .padding(.trailing, AppTheme.Spacing.small)
            .padding(.bottom, AppTheme.Spacing.medium)
        }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: episode.isWatched)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovering)
        .sheet(isPresented: $showingShareSheet) {
            EpisodeSharePopup(
                episode: episode,
                onDismiss: { showingShareSheet = false }
            )
        }
    }

    // MARK: - Popover

    @ViewBuilder
    private var popoverContent: some View {
        let green = Color.semanticGreen(for: colorScheme)
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("EPISODE \(episode.episodeNumber)")
                        .font(AppTheme.Font.small)
                        .foregroundStyle(.secondary)
                        .kerning(0.8)

                    Text(episode.name.isEmpty ? "Episode \(episode.episodeNumber)" : episode.name)
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(.primary)
                }

                Spacer()

                if episode.isWatched {
                    HStack(spacing: 4) {
                        let watchDate = episode.watchedDate ?? episode.lastWatchedDate
                        if let watchDate {
                            Text(watchDate.formatted(date: .abbreviated, time: .omitted))
                                .font(AppTheme.Font.tiny)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("WATCHED")
                                .font(AppTheme.Font.tiny)
                                .foregroundStyle(.secondary)
                                .kerning(0.6)
                        }

                        // Rewatched: the badge date is the latest occurrence, so
                        // surface the original first watch next to it.
                        if let first = episode.firstWatchedDate,
                           let watchDate,
                           watchDate > first.addingTimeInterval(.days1) {
                            Text("·")
                                .font(AppTheme.Font.tiny)
                                .foregroundStyle(.tertiary)
                            Text("first \(first.formatted(date: .abbreviated, time: .omitted))")
                                .font(AppTheme.Font.tiny)
                                .foregroundStyle(.tertiary)
                                .help("First watched \(first.formatted(date: .abbreviated, time: .omitted))")
                        }

                        Button {
                            customWatchDate = episode.watchedDate ?? episode.lastWatchedDate ?? Date()
                            showingDatePicker.toggle()
                        } label: {
                            Image(systemName: "pencil")
                                .font(AppTheme.Font.tiny)
                                .foregroundStyle(accent)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                        .help("Change watch date")
                        .accessibilityLabel("Change watch date")
                        .contentShape(Rectangle())
                    }
                    .padding(.horizontal, AppTheme.Spacing.tiny)
                    .padding(.vertical, AppTheme.Spacing.micro)
                    .background(green.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.micro))
                }
            }

            let dateString: String? = episode.airDateAsDate?.formatted(
                date: .abbreviated, time: .omitted)
            let runtimeString: String? = (episode.runtime ?? 0) > 0 ? DateUtils.formatRuntime(episode.runtime) : nil

            if dateString != nil || runtimeString != nil {
                HStack(spacing: 0) {
                    if let dateStr = dateString { Text(dateStr) }
                    if dateString != nil && runtimeString != nil {
                        Text(" \u{00B7} ").foregroundStyle(.secondary.opacity(0.5))
                    }
                    if let runStr = runtimeString { Text(runStr) }
                }
                .font(AppTheme.Font.label)
                .foregroundStyle(.secondary)
            }

            if !episode.overview.isEmpty {
                ScrollView(showsIndicators: false) {
                    Text(episode.overview)
                        .font(AppTheme.Font.label)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, AppTheme.Spacing.micro)
            }

            HStack {
                Spacer()
                Button {
                    prepareShare()
                } label: {
                    Label("Share Episode", systemImage: "square.and.arrow.up")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.tiny)
                        .background(Capsule().fill(accent))
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())
                .help("Share this episode")
                .accessibilityLabel("Share episode")
            }
            .padding(.top, AppTheme.Spacing.micro)
        }
        .padding(AppTheme.Spacing.medium)
        .frame(width: 280)
        .frame(maxHeight: 220)
    }

    @ViewBuilder
    private var datePickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Edit Watch Date")
                .font(AppTheme.Font.bodyBold)
                .foregroundStyle(.primary)

            DatePicker(
                "Watch Date",
                selection: $customWatchDate,
                displayedComponents: [.date]
            )
            .datePickerStyle(.graphical)
            .labelsHidden()

            HStack {
                Button("Today") {
                    customWatchDate = Date()
                    saveWatchDate(customWatchDate)
                    showingDatePicker = false
                }
                .buttonStyle(.plain)
                .font(AppTheme.Font.caption2)
                .frame(minHeight: 44)
                .contentShape(Rectangle())

                Spacer()

                Button("Save") {
                    saveWatchDate(customWatchDate)
                    showingDatePicker = false
                }
                .buttonStyle(.borderedProminent)
                .font(AppTheme.Font.caption2)
            }
        }
        .padding(AppTheme.Spacing.small)
        .frame(width: 240)
    }
}

#if DEBUG
    #Preview {
        let details: TVShowDetails = {
            let d = TVShowDetails(tmdbID: 0)
            let season1 = TVSeason(seasonNumber: 1, name: "Season 1", episodeCount: 2, airDate: nil)
            let ep1 = TVEpisode(
                episodeNumber: 1, seasonNumber: 1, name: "Pilot", overview: "", airDate: nil,
                runtime: 42)
            let ep2 = TVEpisode(
                episodeNumber: 2, seasonNumber: 1, name: "Second", overview: "", airDate: nil,
                runtime: 44)
            ep1.season = season1
            ep2.season = season1
            season1.episodes = [ep1, ep2]
            d.seasons = [season1]
            return d
        }()

        return TVTrackingView(
            tvDetails: details,
            themeColor: AppTheme.Colors.accent,
            onWatchedToggle: {},
            selectedSeasonNumber: .constant(1)
        )
        .padding()
    }
#endif

