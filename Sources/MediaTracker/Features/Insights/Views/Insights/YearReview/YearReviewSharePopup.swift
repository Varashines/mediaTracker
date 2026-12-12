import SwiftUI
import AppKit
import SwiftData

/// Per-year, per-filter curated picks for the Year in Review share card.
/// Stored as stable media IDs (`tv_123`, `movie_456`) so the list survives
/// popup close/reopen and doesn't depend on transient SwiftData identities.
enum YearReviewShareSelectionStore {
    static func load(year: Int, scope: YearReviewShareScope) -> [String]? {
        guard let ids = UserDefaults.standard.stringArray(forKey: key(year: year, scope: scope)),
              !ids.isEmpty else { return nil }
        return ids
    }

    static func save(_ mediaIDs: [String], year: Int, scope: YearReviewShareScope) {
        guard !mediaIDs.isEmpty else {
            reset(year: year, scope: scope)
            return
        }
        UserDefaults.standard.set(mediaIDs, forKey: key(year: year, scope: scope))
    }

    static func reset(year: Int, scope: YearReviewShareScope) {
        UserDefaults.standard.removeObject(forKey: key(year: year, scope: scope))
    }

    private static func key(year: Int, scope: YearReviewShareScope) -> String {
        "yearReview.share.ten.v2.\(year).\(scope.rawValue)"
    }
}

/// A recap preview with an optional visual editor for its loved-title poster wall.
struct YearReviewSharePopup: View {
    let review: YearInReview
    let onDismiss: () -> Void

    /// Ranking inputs are fixed for the popup's lifetime, so they are computed
    /// once in `init` instead of being rebuilt on every body access (the old
    /// computed properties re-ran a full title sort and an engagement pass each
    /// time they were read, and the body reads them many times).
    private let candidatesByScope: [YearReviewShareScope: [YearWatchedTitle]]
    private let candidateByID: [PersistentIdentifier: YearWatchedTitle]

    private let previewScale: CGFloat = 0.58

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTitleIDs: [PersistentIdentifier] = []
    @State private var scope: YearReviewShareScope = .all
    @State private var posterImages: [PersistentIdentifier: CGImage] = [:]
    @State private var isPreparing = true
    @State private var showsPicker = false
    @State private var sharedImage: NSImage?
    @State private var showsShareMenu = false

    private struct CandidateEngagement {
        let days: Int
        let firstWatched: Date
    }

    /// One poster load crossing the task-group boundary. `CGImage` is immutable
    /// and only touched on the main actor; the wrapper exists because CoreGraphics
    /// types are not annotated `Sendable`.
    private struct LoadedPoster: @unchecked Sendable {
        let id: PersistentIdentifier
        let image: CGImage?
    }

    init(review: YearInReview, onDismiss: @escaping () -> Void) {
        self.review = review
        self.onDismiss = onDismiss

        let engagement = Self.engagementByID(in: review)
        let cutoff = Self.reviewCutoff(for: review)
        let favorites = review.favoriteCandidates()

        func score(_ title: YearWatchedTitle) -> Double {
            Self.candidateScore(title, review: review, cutoff: cutoff, engagement: engagement[title.id])
        }
        func ranked(_ titles: [YearWatchedTitle]) -> [YearWatchedTitle] {
            titles.sorted { lhs, rhs in
                let lRank = Self.tasteRank(lhs.tasteValue)
                let rRank = Self.tasteRank(rhs.tasteValue)
                if lRank != rRank { return lRank < rRank }
                let lScore = score(lhs)
                let rScore = score(rhs)
                if lScore != rScore { return lScore > rScore }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }

        let series = ranked(favorites.filter { $0.type == .tvShow })
        let films = ranked(favorites.filter { $0.type == .movie })
        let all = YearReviewShareScoring.merged(series: series, films: films)
        self.candidatesByScope = [.all: all, .series: series, .films: films]
        self.candidateByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    }

    private static func engagementByID(in review: YearInReview) -> [PersistentIdentifier: CandidateEngagement] {
        var result: [PersistentIdentifier: CandidateEngagement] = [:]
        for (day, titles) in review.titlesByDay {
            for title in titles {
                let existing = result[title.id]
                result[title.id] = CandidateEngagement(
                    days: (existing?.days ?? 0) + 1,
                    firstWatched: min(existing?.firstWatched ?? day, day)
                )
            }
        }
        return result
    }

    private var scopeCandidates: [YearWatchedTitle] {
        candidatesByScope[scope] ?? []
    }

    /// Scores are normalized 0...1 and deliberately never use volume.
    /// TV and films have separate formulas; see `YearReviewShareScoring`.
    private static func candidateScore(
        _ title: YearWatchedTitle,
        review: YearInReview,
        cutoff: Date,
        engagement: CandidateEngagement?
    ) -> Double {
        switch title.type {
        case .tvShow:
            guard let pattern = review.titleWatchPatterns[title.mediaID], pattern.episodeCount > 0 else {
                return 0
            }
            return YearReviewShareScoring.tvScore(pattern: pattern, cutoff: cutoff)
        case .movie:
            return YearReviewShareScoring.filmScore(
                releaseDate: review.releaseDateByMediaID[title.mediaID],
                firstWatched: engagement?.firstWatched,
                watchDays: engagement?.days ?? 0
            )
        }
    }

    private static func reviewCutoff(for review: YearInReview) -> Date {
        let calendar = Calendar.current
        let end = calendar.date(from: DateComponents(year: review.year + 1, month: 1, day: 1)) ?? Date()
        return min(Date(), end)
    }

    private var scopeContext: String {
        switch scope {
        case .all:
            return "All · released in \(review.year) · Loved or Liked · merged by category percentile (TV: keep-up/binge, films: prompt/repeat)"
        case .series:
            return "TV Shows · released in \(review.year) · Loved or Liked · ranked by weekly keeping-up + binge + completion"
        case .films:
            return "Films · released in \(review.year) · Loved or Liked · ranked by release-to-watch promptness + repeat"
        }
    }

    private static func tasteRank(_ taste: String) -> Int {
        switch taste {
        case "Love", "Loved": return 0
        case "Like", "Liked": return 1
        default: return 2
        }
    }

    private var selectedTitles: [YearWatchedTitle] {
        selectedTitleIDs.compactMap { candidateByID[$0] }
    }

    private var posterPickLimit: Int {
        min(8, scopeCandidates.count)
    }

    private var totalPickLimit: Int {
        min(10, scopeCandidates.count)
    }

    private var automaticTitleIDs: [PersistentIdentifier] {
        if scope == .all {
            // True overall ranking, with a 4/4 guardrail so the All card
            // never collapses into a TV-only list.
            return YearReviewShareScoring
                .balancedSelection(from: scopeCandidates, limit: totalPickLimit)
                .map { $0.id }
        }
        return scopeCandidates.prefix(totalPickLimit).map(\.id)
    }

    private var posterPickCount: Int {
        min(selectedTitleIDs.count, posterPickLimit)
    }

    private var textPickCount: Int {
        max(0, selectedTitleIDs.count - posterPickLimit)
    }

    private var pickerInstruction: String {
        "\(posterPickCount) of \(posterPickLimit) poster picks · \(textPickCount) of \(max(0, totalPickLimit - posterPickLimit)) text picks"
    }

    private var cardHighlights: [YearReviewShareHighlight] {
        selectedTitles.map {
            YearReviewShareHighlight(id: $0.id, title: $0.title, posterImage: posterImages[$0.id])
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            previewPanel

            if showsShareMenu, let sharedImage {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { showsShareMenu = false }

                CustomShareMenuView(
                    image: sharedImage,
                    title: "\(review.year) \(scope.shareTitle)",
                    onDismiss: {
                        showsShareMenu = false
                        onDismiss()
                    }
                )
            }
        }
        .task(id: review.year) {
            loadSelection()
            await loadSelectedPosters()
        }
        .onChange(of: scope) { _, _ in
            posterImages = [:]
            loadSelection()
            Task { @MainActor in
                await loadSelectedPosters()
            }
        }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springGentle), value: showsPicker)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springGentle), value: showsShareMenu)
    }

    private var previewPanel: some View {
        VStack(spacing: AppTheme.Spacing.medium) {
            header

            Picker("Scope", selection: $scope) {
                ForEach(YearReviewShareScope.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 300)
            .labelsHidden()

            if showsPicker {
                HStack(alignment: .top, spacing: AppTheme.Spacing.large) {
                    cardPreview

                    titlePicker
                        .frame(
                            width: 420,
                            height: YearReviewShareCardView.cardSize.height * previewScale,
                            alignment: .topLeading
                        )
                        .background {
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .fill(AppTheme.Colors.surface(for: colorScheme))
                        }
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            } else {
                cardPreview
            }

            HStack(spacing: AppTheme.Spacing.small) {
                Button {
                    showsPicker.toggle()
                } label: {
                    Label(showsPicker ? "Done Editing" : "Edit Picks", systemImage: "square.grid.2x2")
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.compact)
                        .background(.primary.opacity(0.07), in: Capsule())
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())

                Button(action: exportCard) {
                    Label(
                        isPreparing ? "Preparing…" : "Share Recap",
                        systemImage: isPreparing ? "arrow.triangle.2.circlepath" : "square.and.arrow.up"
                    )
                    .font(AppTheme.Font.bodyBold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.compact)
                    .background(AppTheme.Colors.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())
                .disabled(isPreparing || selectedTitleIDs.isEmpty)
            }
        }
        .padding(AppTheme.Spacing.large)
        .frame(width: showsPicker ? 830 : 430)
        .background {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .fill(AppTheme.Colors.background(for: colorScheme))
                .overlay {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                        .fill(AppTheme.Colors.accent.opacity(colorScheme == .dark ? 0.08 : 0.04))
                    RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                        .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.5), radius: 30, y: 15)
        }
    }

    private var cardPreview: some View {
        YearReviewShareCardView(review: review, highlights: cardHighlights, scope: scope)
            .scaleEffect(previewScale)
            .frame(
                width: YearReviewShareCardView.cardSize.width * previewScale,
                height: YearReviewShareCardView.cardSize.height * previewScale
            )
            .shadow(color: .black.opacity(0.55), radius: AppTheme.Spacing.large, y: AppTheme.Spacing.small)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.micro) {
                Text("SHARE YOUR RECAP")
                    .font(AppTheme.Font.caption)
                    .kerning(AppTheme.Kerning.wide)
                    .foregroundStyle(AppTheme.Colors.accent)
                Text("\(review.year) Year in Media")
                    .font(AppTheme.Font.title3)
                    .foregroundStyle(.primary)
            }

            Spacer()

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary, .primary.opacity(0.1))
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -AppTheme.Spacing.medium)
            .accessibilityLabel("Close")
            .help("Close")
        }
    }

    @MainActor
    private func loadSelectedPosters() async {
        isPreparing = true
        defer { isPreparing = false }
        let pending = selectedTitles.filter { posterImages[$0.id] == nil && $0.posterURL != nil }
        // Load in parallel: the old loop awaited each poster before starting
        // the next one. ImageCache bounds its own in-flight work, so handing it
        // several requests at once is safe.
        await withTaskGroup(of: LoadedPoster.self) { group in
            for title in pending {
                guard let posterURL = title.posterURL else { continue }
                let id = title.id
                group.addTask {
                    let image = await ImageCache.shared.get(
                        forKey: posterURL,
                        targetSize: AppTheme.Thumbnail.large,
                        priority: .critical
                    )?.image
                    return LoadedPoster(id: id, image: image)
                }
            }
            for await loaded in group {
                if let image = loaded.image {
                    posterImages[loaded.id] = image
                }
            }
        }
    }

    private var titlePicker: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.tiny) {
            HStack {
                VStack(alignment: .leading, spacing: AppTheme.Spacing.micro) {
                    Text("TOP \(totalPickLimit) PICKS")
                        .font(AppTheme.Font.caption)
                        .kerning(AppTheme.Kerning.wide)
                        .foregroundStyle(.secondary)

                    Text(scopeContext)
                        .font(AppTheme.Font.label)
                        .foregroundStyle(.secondary)

                    Text(pickerInstruction)
                        .font(AppTheme.Font.label)
                        .foregroundStyle(.secondary)

                    Text("Click a ranked title to remove it.")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Restore Auto") {
                    YearReviewShareSelectionStore.reset(year: review.year, scope: scope)
                    selectedTitleIDs = automaticTitleIDs
                }
                .buttonStyle(.plain)
                .font(AppTheme.Font.caption)
                .foregroundStyle(AppTheme.Colors.accent)
                .contentShape(Rectangle())
            }

            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: AppTheme.Spacing.tiny), count: 3),
                    spacing: AppTheme.Spacing.small
                ) {
                    ForEach(scopeCandidates) { title in
                        lovedTitlePickerCell(title)
                    }
                }
                .padding(AppTheme.Spacing.micro)
            }
        }
        .padding(AppTheme.Spacing.small)
    }

    private func lovedTitlePickerCell(_ title: YearWatchedTitle) -> some View {
        let rank = selectedTitleIDs.firstIndex(of: title.id).map { $0 + 1 }
        return Button {
            toggle(title)
        } label: {
            VStack(spacing: AppTheme.Spacing.mini) {
                CachedImage(
                    url: title.posterURL.flatMap(URL.init(string:)),
                    targetSize: AppTheme.Thumbnail.small,
                    priority: .normal
                ) {
                    Color.primary.opacity(0.08)
                }
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous)
                        .stroke(rank == nil ? AppTheme.Colors.strokeDefault(for: colorScheme) : AppTheme.Colors.accent, lineWidth: rank == nil ? 1 : 3)
                    if let rank {
                        Text("#\(rank)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, AppTheme.Spacing.mini)
                            .padding(.vertical, AppTheme.Spacing.micro)
                            .background(AppTheme.Colors.accent, in: Capsule())
                            .padding(AppTheme.Spacing.micro)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }

                Text(title.title)
                    .font(AppTheme.Font.caption2)
                    .foregroundStyle(rank == nil ? .secondary : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel(title.title)
        .accessibilityAddTraits(rank == nil ? [] : .isSelected)
    }

    private func toggle(_ title: YearWatchedTitle) {
        if let index = selectedTitleIDs.firstIndex(of: title.id) {
            selectedTitleIDs.remove(at: index)
        } else {
            guard selectedTitleIDs.count < totalPickLimit else { return }
            selectedTitleIDs.append(title.id)
        }
        persistSelection()
        Task { @MainActor in
            await loadSelectedPosters()
        }
    }

    private func loadSelection() {
        if let saved = YearReviewShareSelectionStore.load(year: review.year, scope: scope) {
            let byMediaID = Dictionary(uniqueKeysWithValues: scopeCandidates.map { ($0.mediaID, $0.id) })
            let resolved = saved.compactMap { byMediaID[$0] }
            if !resolved.isEmpty {
                selectedTitleIDs = resolved
                return
            }
        }
        selectedTitleIDs = automaticTitleIDs
    }

    private func persistSelection() {
        let mediaIDs = selectedTitles.map(\.mediaID)
        YearReviewShareSelectionStore.save(mediaIDs, year: review.year, scope: scope)
    }

    @MainActor
    private func exportCard() {
        let card = YearReviewShareCardView(review: review, highlights: cardHighlights, scope: scope)
        guard let image = card.renderToImage() else { return }
        sharedImage = image
        showsShareMenu = true
    }
}
