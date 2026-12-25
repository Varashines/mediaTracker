import SwiftUI

enum ShareCardBackdropStyle: Equatable {
    case title
    case recap
    case passport
}

struct ShareCardBackdrop: View {
    let style: ShareCardBackdropStyle
    let accent: Color
    let secondary: Color

    private var baseColor: Color {
        switch style {
        case .title: AppTheme.ShareCard.titleBase
        case .recap: AppTheme.ShareCard.recapBase
        case .passport: AppTheme.ShareCard.passportBase
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                baseColor

                LinearGradient(
                    colors: [accent.opacity(0.42), .clear, secondary.opacity(0.28)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                RadialGradient(
                    colors: [accent.opacity(0.24), .clear],
                    center: .topTrailing,
                    startRadius: proxy.size.width * 0.03,
                    endRadius: proxy.size.width * 1.05
                )

                if style == .title {
                    Circle()
                        .fill(secondary.opacity(0.16))
                        .frame(width: proxy.size.width * 0.70, height: proxy.size.width * 0.70)
                        .blur(radius: 42)
                        .offset(x: proxy.size.width * 0.38, y: proxy.size.height * 0.36)
                } else if style == .recap {
                    RoundedRectangle(cornerRadius: proxy.size.width * 0.40, style: .continuous)
                        .stroke(secondary.opacity(0.16), lineWidth: 28)
                        .frame(width: proxy.size.width * 1.05, height: proxy.size.height * 0.38)
                        .rotationEffect(.degrees(-18))
                        .offset(x: -proxy.size.width * 0.38, y: proxy.size.height * 0.40)
                } else {
                    Capsule()
                        .fill(accent.opacity(0.12))
                        .frame(width: proxy.size.width * 1.24, height: proxy.size.height * 0.28)
                        .rotationEffect(.degrees(28))
                        .offset(x: proxy.size.width * 0.30, y: proxy.size.height * 0.40)
                }

                LinearGradient(
                    colors: [.clear, .black.opacity(0.22)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                Rectangle()
                    .fill(.white.opacity(AppTheme.ShareCard.textureOpacity))
                    .blendMode(.overlay)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
    }
}

struct MediaShareCardView: View {
    let item: MediaItem
    var customCast: [SimpleCastMember]? = nil
    var seasonLabel: String? = nil

    /// Single source of truth for the card's rendered dimensions. The preview
    /// scales from this, so it can never drift from the exported image.
    static let cardSize = CGSize(width: 400, height: 700)

    private var themeColor: Color {
        if let hex = item.themeColorHex, let color = Color(themeHex: hex) {
            return color
        }
        if let networkName = item.cachedNetwork {
            let first = networkName.commaSeparatedValues.first ?? networkName
            if let netColor = NetworkThemeManager.shared.color(for: first) {
                return netColor
            }
        }
        return Color(red: 0.25, green: 0.45, blue: 0.65)
    }

    private var secondaryColor: Color {
        item.themeSecondaryColorHex.flatMap { Color(themeHex: $0) } ?? themeColor
    }

    private var releaseYearString: String? {
        guard let date = item.releaseDate else { return nil }
        let year = Calendar.current.component(.year, from: date)
        return year > 0 ? "\(year)" : nil
    }

    private var networkNameString: String? {
        guard let net = item.cachedNetwork else { return nil }
        return net.commaSeparatedValues.first
    }

    private var seasonsCountString: String? {
        guard let tv = item.tvShowDetails else { return nil }
        // Exclude Season 0 (Specials) from the fallback season count.
        let count = (tv.numberOfSeasons ?? 0) > 0
            ? (tv.numberOfSeasons ?? 0)
            : tv.seasons.liveModels.filter { $0.seasonNumber > 0 }.count
        return count > 0 ? "\(count) SEASON\(count == 1 ? "" : "S")" : nil
    }

    private var episodesCountString: String? {
        guard let tv = item.tvShowDetails else { return nil }
        // totalEpisodesCount and numberOfEpisodes already exclude Season 0;
        // the reduce fallback must also skip specials.
        let count = tv.totalEpisodesCount > 0
            ? tv.totalEpisodesCount
            : (tv.numberOfEpisodes ?? tv.seasons.liveModels
                .filter { $0.seasonNumber > 0 }
                .reduce(0) { $0 + max($1.episodeCount, $1.episodes.count) })
        return count > 0 ? "\(count) EPISODE\(count == 1 ? "" : "S")" : nil
    }

    private var isTV: Bool { item.type == .tvShow }
    private var placeholderIcon: String { isTV ? "tv.fill" : "film.fill" }
    private var creditLabel: String { isTV ? "CREATED BY" : "DIR." }

    var body: some View {
        VStack(spacing: 14) {
            headerBar
            posterSection
            infoSection
            tasteAndMoodSection
        }
        .padding(.vertical, AppTheme.Spacing.grid)
        .padding(.horizontal, AppTheme.Spacing.medium)
        .frame(width: Self.cardSize.width, height: Self.cardSize.height)
        .background {
            ShareCardBackdrop(style: .title, accent: themeColor, secondary: secondaryColor)
        }
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            themeColor.opacity(0.80),
                            Color.white.opacity(0.40),
                            secondaryColor.opacity(0.60),
                            Color.white.opacity(0.15)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.5
                )
        )
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack {
            HStack(spacing: 8) {
                if let appIcon = NSImage(named: "AppIcon") {
                    Image(nsImage: appIcon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous))
                        .shadow(color: themeColor.opacity(0.4), radius: 4, x: 0, y: 2)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous)
                            .fill(themeColor.opacity(0.18))
                            .frame(width: 24, height: 24)
                        Image(systemName: placeholderIcon)
                            .font(AppTheme.Font.captionBold)
                            .foregroundStyle(themeColor)
                    }
                }
                Text("MEDIATRACKER")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .kerning(1.8)
                    .foregroundStyle(.white.opacity(0.95))
            }

            Spacer()

            HStack(spacing: 6) {
                if isTV, let network = networkNameString {
                    Text(network.uppercased())
                        .font(AppTheme.Font.monoBadgeBlack)
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(
                            Capsule()
                                .fill(themeColor.opacity(0.35))
                                .overlay(Capsule().stroke(themeColor.opacity(0.6), lineWidth: 0.8))
                        )
                }
                if let yearStr = releaseYearString {
                    Text(yearStr)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(
                            Capsule()
                                .fill(isTV ? .white.opacity(0.12) : themeColor.opacity(0.35))
                                .overlay(Capsule().stroke(isTV ? .white.opacity(0.2) : themeColor.opacity(0.6), lineWidth: 0.8))
                        )
                }
                if let seasonLabel {
                    Text(seasonLabel)
                        .font(.system(size: 9, weight: .black, design: .monospaced))
                        .kerning(0.8)
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(
                            Capsule()
                                .fill(themeColor.opacity(0.28))
                                .overlay(Capsule().stroke(themeColor.opacity(0.65), lineWidth: 0.8))
                        )
                }
            }
        }
    }

    // MARK: - Poster Section

    @ViewBuilder
    private var posterSection: some View {
        if isTV {
            posterWithSideSpecs
        } else {
            centeredPoster
        }
    }

    private var centeredPoster: some View {
        CachedImage(url: posterURL, targetSize: .thumbLarge) { _ in } placeholder: {
            posterPlaceholder
        }
        .aspectRatio(contentMode: .fill)
        .frame(width: 260, height: 390)
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.40), themeColor.opacity(0.30), Color.white.opacity(0.15)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: themeColor.opacity(0.65), radius: 28, x: 0, y: 14)
        .shadow(color: .black.opacity(0.75), radius: 14, x: 0, y: 8)
    }

    private var posterWithSideSpecs: some View {
        HStack(spacing: 10) {
            if let seasonsStr = seasonsCountString {
                Text(seasonsStr)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .kerning(2.2)
                    .foregroundStyle(.white.opacity(0.75))
                    .rotationEffect(.degrees(-90))
                    .fixedSize()
                    .frame(width: 22)
            } else {
                Spacer().frame(width: 22)
            }

            centeredPoster

            if let episodesStr = episodesCountString {
                Text(episodesStr)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .kerning(2.2)
                    .foregroundStyle(.white.opacity(0.75))
                    .rotationEffect(.degrees(90))
                    .fixedSize()
                    .frame(width: 22)
            } else {
                Spacer().frame(width: 22)
            }
        }
    }

    private var posterPlaceholder: some View {
        RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
            .fill(themeColor.opacity(0.15))
            .overlay(
                Image(systemName: placeholderIcon)
                    .font(.system(size: 40))
                    .foregroundStyle(themeColor.opacity(0.4))
            )
    }

    // MARK: - Info Section

    private var infoSection: some View {
        VStack(spacing: 7) {
            Text(item.title)
                .font(.system(size: item.title.count > 24 ? 16.5 : 20, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)

            if let creator = item.cachedCreators.first {
                HStack(spacing: 5) {
                    Text(creditLabel)
                        .font(.system(size: 8.5, weight: .black, design: .monospaced))
                        .kerning(0.6)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(Capsule().fill(brightAccent.opacity(0.20)))
                        .overlay(Capsule().stroke(brightAccent.opacity(0.55), lineWidth: 0.7))
                    Text(creator)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            let topCast = customCast ?? Array(item.displayCast.prefix(3))
            if !topCast.isEmpty {
                let castNames = topCast.map(\.name).joined(separator: ", ")
                Text(castNames)
                    .font(.system(size: castNames.count > 45 ? 10 : castNames.count > 30 ? 11 : 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }

            if !item.cachedGenres.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(item.cachedGenres.prefix(3)), id: \.self) { genre in
                        Text(genre.uppercased())
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, AppTheme.Spacing.tiny)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(.white.opacity(0.08)))
                            .overlay(
                                Capsule()
                                    .stroke(.white.opacity(0.15), lineWidth: 0.8)
                            )
                    }
                }
                .padding(.top, AppTheme.Spacing.micro)
            }
        }
    }

    /// Theme accent brightened for legibility on the card's dark background.
    private var brightAccent: Color {
        themeColor.highContrastAccent(colorScheme: .dark)
    }

    // MARK: - Taste & Mood

    @ViewBuilder
    private var tasteAndMoodSection: some View {
        let hasTaste = item.taste != nil && item.taste != TasteValue.none
        let hasMood = item.mood != nil

        if hasTaste || hasMood {
            HStack(spacing: 10) {
                if let taste = item.taste, taste != TasteValue.none {
                    HStack(spacing: 5) {
                        Image(systemName: taste.iconName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(taste.color)
                        Text(taste.rawValue.uppercased())
                            .font(AppTheme.Font.captionStrong)
                            .kerning(1.1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.tiny)
                    .background(Capsule().fill(taste.color.opacity(0.35)))
                    .overlay(Capsule().stroke(taste.color.opacity(0.65), lineWidth: 1))
                    .shadow(color: taste.color.opacity(0.35), radius: 6, x: 0, y: 2)
                }

                if let moodRaw = item.mood, let mood = Mood(rawValue: moodRaw) {
                    HStack(spacing: 5) {
                        Image(systemName: mood.emoji)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(mood.color)
                        Text(mood.rawValue)
                            .font(AppTheme.Font.captionStrong)
                            .kerning(1.1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.tiny)
                    .background(Capsule().fill(.white.opacity(0.12)))
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var posterURL: URL? {
        guard let posterURL = item.effectivePosterURL else { return nil }
        return URL(string: posterURL)
    }

    @MainActor
    func renderToImage() -> NSImage? {
        renderToNSImage(width: Self.cardSize.width, height: Self.cardSize.height)
    }
}

extension View {
    @MainActor
    func renderToNSImage(width: CGFloat, height: CGFloat, scale: CGFloat = 3.0) -> NSImage? {
        let sized = self.frame(width: width, height: height)
        let renderer = ImageRenderer(content: sized)
        renderer.scale = scale
        renderer.proposedSize = ProposedViewSize(width: width, height: height)
        if let image = renderer.nsImage { return image }

        // ImageRenderer can return nil for views containing async/cached subviews.
        // Fall back to an AppKit hosting view snapshot so Share Card always works.
        let host = NSHostingView(rootView: sized)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        return image
    }
}
