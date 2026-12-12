import SwiftData
import SwiftUI

/// One still that can appear on the episode card. TMDB and TVMaze often hold
/// different frames, so the share sheet lets the person choose.
struct EpisodeArtworkOption: Identifiable, Equatable {
    let id: String
    let label: String
    let url: URL
}

/// Share flow for a single episode. Artwork is not persisted anywhere, so both
/// sources are fetched when the share sheet opens — no schema change, no
/// background refresh. If neither request returns an image the card falls back
/// to the series artwork.
struct EpisodeSharePopup: View {
    let episode: TVEpisode
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var metadata: EpisodeShareMetadata?
    @State private var artworkOptions: [EpisodeArtworkOption] = []
    @State private var selectedArtworkID: String?
    @State private var showsOverview = true
    @State private var showsAbsoluteNumber = false
    @State private var showsLogo = true
    @State private var customShareImage: NSImage?
    @State private var showCustomShareMenu = false
    @FocusState private var closeButtonFocused: Bool

    private var selectedArtworkURL: URL? {
        artworkOptions.first { $0.id == selectedArtworkID }?.url
    }

    /// The card exports at 640×400; the sheet shows it at just under half size
    /// so it fits the 360pt panel.
    private let previewScale: CGFloat = 0.47

    var body: some View {
        ZStack {
            panel

            if showCustomShareMenu, let image = customShareImage {
                ZStack {
                    Color.black.opacity(0.4)
                        .ignoresSafeArea()
                        .onTapGesture { showCustomShareMenu = false }

                    CustomShareMenuView(
                        image: image,
                        title: metadata.map { "\($0.seriesTitle) \($0.episodeCode)" } ?? episode.name,
                        onDismiss: {
                            showCustomShareMenu = false
                            onDismiss()
                        },
                        themeColor: metadata?.themeColor ?? AppTheme.Colors.accent,
                        secondaryColor: metadata?.secondaryColor
                    )
                }
                .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
        }
        .frame(width: 360)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .fill(colorScheme == .dark ? Color(white: 0.10) : Color(white: 0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .stroke(Color.primary.opacity(0.15), lineWidth: 1)
        )
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: showCustomShareMenu)
        .onExitCommand {
            guard !showCustomShareMenu else { return }
            onDismiss()
        }
        .task { await load() }
        .onAppear { closeButtonFocused = true }
    }

    // MARK: - Panel

    private var panel: some View {
        VStack(spacing: 18) {
            headerRow

            if let metadata {
                EpisodeShareCardView(
                    metadata: metadata,
                    artworkURL: selectedArtworkURL,
                    showAbsoluteNumber: showsAbsoluteNumber,
                    showsOverview: showsOverview,
                    showsLogo: showsLogo
                )
                .scaleEffect(previewScale)
                .frame(
                    width: EpisodeShareCardView.cardSize.width * previewScale,
                    height: EpisodeShareCardView.cardSize.height * previewScale
                )
                .shadow(color: .black.opacity(0.45), radius: 24, y: 12)

                if artworkOptions.count > 1 {
                    artworkSelector
                } else if artworkOptions.isEmpty {
                    Text("No episode artwork found — using series artwork")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                optionsRow(metadata)

                shareButton(metadata)
            } else {
                loadingState
            }
        }
        .padding(AppTheme.Spacing.large)
    }

    private var headerRow: some View {
        HStack {
            Text("SHARE EPISODE")
                .font(.system(size: 12, weight: .black, design: .monospaced))
                .kerning(1.8)
                .foregroundStyle(.primary)

            Spacer()

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary, Color.primary.opacity(0.12))
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -AppTheme.Spacing.medium)
            .accessibilityLabel("Close")
            .focused($closeButtonFocused)
            .help("Close")
        }
    }

    private var artworkSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ARTWORK")
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .kerning(1.4)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                ForEach(artworkOptions) { option in
                    artworkTile(option)
                }
            }
        }
    }

    private func artworkTile(_ option: EpisodeArtworkOption) -> some View {
        let isSelected = option.id == selectedArtworkID
        return Button {
            selectedArtworkID = option.id
        } label: {
            VStack(spacing: 6) {
                CachedImage(url: option.url, targetSize: nil) { _ in
                } placeholder: {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .overlay(ProgressView().controlSize(.small))
                }
                .aspectRatio(contentMode: .fill)
                .frame(height: 76)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.appleTV, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.appleTV, style: .continuous)
                        .stroke(
                            isSelected ? AppTheme.Colors.accent : Color.primary.opacity(0.12),
                            lineWidth: isSelected ? 2 : 1
                        )
                )
                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white, AppTheme.Colors.accent)
                            .background(Circle().fill(.white).frame(width: 12, height: 12))
                            .padding(AppTheme.Spacing.micro)
                    }
                }

                Text(option.label)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .kerning(0.8)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("Use \(option.label) artwork")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func optionsRow(_ metadata: EpisodeShareMetadata) -> some View {
        HStack(spacing: 8) {
            if metadata.logoURL != nil {
                optionPill("LOGO", icon: "photo", isOn: showsLogo) {
                    showsLogo.toggle()
                }
                .help("Use the series title logo instead of the show name")
            }

            if !metadata.overview.isEmpty {
                optionPill("OVERVIEW", icon: "text.alignleft", isOn: showsOverview) {
                    showsOverview.toggle()
                }
            }

            if metadata.absoluteEpisodeNumber != nil {
                optionPill(
                    "MILESTONE",
                    icon: "star",
                    isOn: showsAbsoluteNumber
                ) {
                    showsAbsoluteNumber.toggle()
                }
                .help("Show the overall episode number instead of \(metadata.episodeCode)")
            }

            Spacer()
        }
    }

    private func optionPill(
        _ title: String,
        icon: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : icon)
                    .font(.system(size: 9, weight: .bold))
                Text(title)
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .kerning(0.7)
            }
            .foregroundStyle(isOn ? .white : .secondary)
            .padding(.horizontal, AppTheme.Spacing.compact)
            .padding(.vertical, AppTheme.Spacing.mini)
            .background(
                Capsule().fill(isOn ? AppTheme.Colors.accent : Color.primary.opacity(0.06))
            )
            .overlay(
                Capsule().stroke(isOn ? .clear : Color.primary.opacity(0.12), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.regular)
            Text("Fetching episode artwork…")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(
            width: EpisodeShareCardView.cardSize.width * previewScale,
            height: EpisodeShareCardView.cardSize.height * previewScale
        )
    }

    private func shareButton(_ metadata: EpisodeShareMetadata) -> some View {
        Button {
            let card = EpisodeShareCardView(
                metadata: metadata,
                artworkURL: selectedArtworkURL,
                showAbsoluteNumber: showsAbsoluteNumber,
                showsOverview: showsOverview,
                showsLogo: showsLogo
            )
            if let image = card.renderToImage() {
                customShareImage = image
                AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showCustomShareMenu = true }
            }
        } label: {
            Label("Share Card", systemImage: "square.and.arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, AppTheme.Spacing.compact)
                .background(Capsule().fill(AppTheme.Colors.accent))
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .shadow(color: AppTheme.Colors.accent.opacity(0.35), radius: 8, y: 4)
    }

    // MARK: - Loading

    @MainActor
    private func load() async {
        guard metadata == nil else { return }

        let tv = episode.season?.tvShowDetails
        let item = tv?.item
        var details: TMDBEpisodeDetails?
        var mazeImageURL: URL?

        if let tmdbID = tv?.tmdbID, tmdbID > 0 {
            details = try? await APIClient.shared.fetchEpisodeDetails(
                tmdbID: tmdbID,
                seasonNumber: episode.seasonNumber,
                episodeNumber: episode.episodeNumber
            )
        }

        if let mazeID = tv?.tvMazeID, mazeID > 0,
           let episodes = try? await APIClient.shared.fetchTVMazeEpisodes(tvMazeID: mazeID),
           let match = episodes.first(where: {
               $0.season == episode.seasonNumber && $0.number == episode.episodeNumber
           }),
           let original = match.image?.original {
            mazeImageURL = URL(string: original)
        }

        let tmdbStillURL = details?.still_path
            .flatMap { APIClient.tmdbImageURL(path: $0, size: "w780") }
            .flatMap(URL.init(string:))

        var options: [EpisodeArtworkOption] = []
        if let tmdbStillURL {
            options.append(EpisodeArtworkOption(id: "tmdb", label: "TMDB", url: tmdbStillURL))
        }
        if let mazeImageURL {
            options.append(EpisodeArtworkOption(id: "tvmaze", label: "TVMAZE", url: mazeImageURL))
        }
        artworkOptions = options
        selectedArtworkID = options.first?.id

        let fallbackURL = (item?.backdropURL ?? item?.effectivePosterURL).flatMap(URL.init(string:))
        let logoURL = item?.effectiveLogoURL.flatMap(URL.init(string:))

        // `ImageRenderer` does not run `.task`, so the card would export with a
        // placeholder unless every selectable still is already in the memory cache.
        for url in options.map(\.url) + [fallbackURL].compactMap({ $0 }) {
            _ = await ImageCache.shared.get(forKey: url.absoluteString, priority: .critical)
        }
        if let logoURL {
            _ = await ImageCache.shared.get(
                forKey: logoURL.absoluteString,
                targetSize: .titleLogoLarge,
                priority: .critical
            )
        }

        metadata = makeMetadata(details: details, item: item, tv: tv, fallbackURL: fallbackURL)
    }

    /// Episode number across the series (specials excluded). Returns nil when a
    /// prior season has no known episode count — a milestone badge must never
    /// show a number the app cannot back up.
    private func absoluteEpisodeNumber(in tv: TVShowDetails?) -> Int? {
        guard let tv, episode.seasonNumber > 0 else { return nil }
        var total = 0
        for season in tv.seasons.liveModels where season.seasonNumber > 0 && season.seasonNumber < episode.seasonNumber {
            let count = max(season.episodeCount, season.episodes.count)
            guard count > 0 else { return nil }
            total += count
        }
        return total + episode.episodeNumber
    }

    private func makeMetadata(
        details: TMDBEpisodeDetails?,
        item: MediaItem?,
        tv: TVShowDetails?,
        fallbackURL: URL?
    ) -> EpisodeShareMetadata {
        let name = details?.name?.nonEmpty ?? episode.name.nonEmpty ?? "Episode \(episode.episodeNumber)"
        let overview = details?.overview?.nonEmpty ?? episode.overview
        let airDate = details?.air_date.flatMap(DateUtils.parseDate) ?? episode.airDateAsDate
        let runtime = details?.runtime ?? episode.runtime
        let watchedDate = episode.watchedDate ?? episode.lastWatchedDate
        let (themeColor, secondaryColor) = themeColors(for: item)

        return EpisodeShareMetadata(
            seriesTitle: item?.title ?? "Unknown Series",
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            absoluteEpisodeNumber: absoluteEpisodeNumber(in: tv),
            episodeName: name,
            overview: overview,
            logoURL: item?.effectiveLogoURL.flatMap(URL.init(string:)),
            airDateText: airDate?.formatted(date: .abbreviated, time: .omitted),
            runtimeText: (runtime ?? 0) > 0 ? DateUtils.formatRuntime(runtime) : nil,
            fallbackArtworkURL: fallbackURL,
            network: item?.cachedNetwork ?? tv?.network,
            isWatched: episode.isWatched,
            watchedDateText: watchedDate?.formatted(date: .abbreviated, time: .omitted),
            themeColor: themeColor,
            secondaryColor: secondaryColor
        )
    }

    private func themeColors(for item: MediaItem?) -> (Color, Color?) {
        if let hex = item?.themeColorHex, let color = Color(themeHex: hex) {
            return (color, item?.themeSecondaryColorHex.flatMap { Color(themeHex: $0) })
        }
        if let network = item?.cachedNetwork?.commaSeparatedValues.first,
           let color = NetworkThemeManager.shared.color(for: network) {
            return (color, nil)
        }
        return (AppTheme.Colors.accent, nil)
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
