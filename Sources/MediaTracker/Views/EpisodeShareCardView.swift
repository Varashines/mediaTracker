import SwiftUI

/// Everything the episode share card needs. Built from the persisted episode
/// plus the one-off episode responses, so the card itself stays a pure value
/// view that can be rendered offscreen for export.
struct EpisodeShareMetadata {
    let seriesTitle: String
    let seasonNumber: Int
    let episodeNumber: Int
    /// Episode number across the whole series, excluding specials. Nil when the
    /// app does not have complete prior-season counts to compute it safely.
    let absoluteEpisodeNumber: Int?
    let episodeName: String
    let overview: String
    /// Series title logo (custom pick preferred by `effectiveLogoURL`). Nil when
    /// the show has no logo, in which case the card shows the title text.
    let logoURL: URL?
    let airDateText: String?
    let runtimeText: String?
    let fallbackArtworkURL: URL?
    let network: String?
    let isWatched: Bool
    let watchedDateText: String?
    let themeColor: Color
    let secondaryColor: Color?

    var episodeCode: String {
        "S\(seasonNumber) · E\(episodeNumber)"
    }
}

struct EpisodeShareCardView: View {
    let metadata: EpisodeShareMetadata
    /// The still the user picked in the share sheet. Falls back to the series
    /// artwork when neither source had an episode image.
    var artworkURL: URL? = nil
    /// When true the badge reads `100TH EPISODE` instead of `S6 · E7`.
    var showAbsoluteNumber = false
    /// The overview is optional so quick shares can stay uncluttered.
    var showsOverview = true
    /// Prefer the series title logo over its name. Falls back to text when the
    /// show has no logo.
    var showsLogo = true

    /// 16:10 landscape. A full-bleed still means hiding the overview never
    /// leaves an empty block the way the old portrait card did.
    static let cardSize = CGSize(width: 640, height: 400)

    private var themeColor: Color { metadata.themeColor }
    private var secondaryColor: Color { metadata.secondaryColor ?? metadata.themeColor }

    private var resolvedArtworkURL: URL? {
        artworkURL ?? metadata.fallbackArtworkURL
    }

    private var badgeText: String {
        guard showAbsoluteNumber, let absolute = metadata.absoluteEpisodeNumber else {
            return metadata.episodeCode
        }
        return "\(ordinal(absolute)) EPISODE"
    }

    private func ordinal(_ number: Int) -> String {
        let suffix: String
        switch (number % 100, number % 10) {
        case (11...13, _): suffix = "TH"
        case (_, 1): suffix = "ST"
        case (_, 2): suffix = "ND"
        case (_, 3): suffix = "RD"
        default: suffix = "TH"
        }
        return "\(number)\(suffix)"
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            backdrop

            VStack(alignment: .leading, spacing: 0) {
                headerBar
                Spacer(minLength: 12)
                textBlock
            }
            .padding(AppTheme.Spacing.grid)
        }
        .frame(width: Self.cardSize.width, height: Self.cardSize.height)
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

    // MARK: - Backdrop

    private var backdrop: some View {
        CachedImage(url: resolvedArtworkURL, targetSize: nil) { _ in
        } placeholder: {
            ShareCardBackdrop(style: .recap, accent: themeColor, secondary: secondaryColor)
        }
        .aspectRatio(contentMode: .fill)
        .frame(width: Self.cardSize.width, height: Self.cardSize.height)
        .clipped()
        .overlay(
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.55), location: 0.0),
                    .init(color: .black.opacity(0.06), location: 0.28),
                    .init(color: .black.opacity(0.18), location: 0.55),
                    .init(color: .black.opacity(0.92), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Header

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
                            .fill(themeColor.opacity(0.22))
                            .frame(width: 24, height: 24)
                        Image(systemName: "sparkles.tv")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }

                Text("MEDIATRACKER")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .kerning(1.8)
                    .foregroundStyle(.white.opacity(0.95))
            }

            Spacer()

            HStack(spacing: 4) {
                if showAbsoluteNumber, metadata.absoluteEpisodeNumber != nil {
                    Image(systemName: "star.fill")
                        .font(.system(size: 8, weight: .bold))
                }
                Text(badgeText)
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .kerning(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, AppTheme.Spacing.small)
            .padding(.vertical, AppTheme.Spacing.micro)
            .background(
                Capsule()
                    .fill(themeColor.opacity(0.38))
                    .overlay(Capsule().stroke(.white.opacity(0.28), lineWidth: 0.8))
            )
        }
        .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1)
    }

    // MARK: - Text

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            seriesTitleView

            Text(metadata.episodeName)
                .font(.system(size: metadata.episodeName.count > 42 ? 22 : 26, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            metadataRow

            if showsOverview, !metadata.overview.isEmpty {
                Text(metadata.overview)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineSpacing(3)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, AppTheme.Spacing.micro)
            }

            footer
                .padding(.top, AppTheme.Spacing.tiny)
        }
        .shadow(color: .black.opacity(0.5), radius: 5, x: 0, y: 1)
    }

    @ViewBuilder
    private var seriesTitleView: some View {
        if showsLogo, let logoURL = metadata.logoURL {
            CachedImage(url: logoURL, targetSize: .titleLogoLarge, priority: .critical) { _ in
            } placeholder: {
                seriesTitleText
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: 320, maxHeight: 64, alignment: .leading)
            .shadow(color: .black.opacity(0.55), radius: 5, x: 0, y: 1)
            .accessibilityLabel(metadata.seriesTitle)
        } else {
            seriesTitleText
        }
    }

    private var seriesTitleText: some View {
        Text(metadata.seriesTitle.uppercased())
            .font(.system(size: 11, weight: .black, design: .monospaced))
            .kerning(1.6)
            .foregroundStyle(themeColor.highContrastAccent(colorScheme: .dark))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    // MARK: - Metadata

    private var metadataRow: some View {
        HStack(spacing: 8) {
            if let airDate = metadata.airDateText {
                Text(airDate.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .kerning(0.8)
                    .foregroundStyle(.white.opacity(0.86))
            }

            if metadata.airDateText != nil && metadata.runtimeText != nil {
                Text("·")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }

            if let runtime = metadata.runtimeText {
                Text(runtime.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .kerning(0.8)
                    .foregroundStyle(.white.opacity(0.86))
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if metadata.isWatched {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text(watchedLabel)
                        .font(.system(size: 9.5, weight: .black, design: .monospaced))
                        .kerning(1.0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, AppTheme.Spacing.small)
                .padding(.vertical, AppTheme.Spacing.tiny)
                .background(Capsule().fill(Color.semanticGreen(for: .dark).opacity(0.40)))
                .overlay(Capsule().stroke(Color.semanticGreen(for: .dark).opacity(0.70), lineWidth: 1))
            } else {
                Text("NOT WATCHED YET")
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .kerning(1.0)
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, AppTheme.Spacing.small)
                    .padding(.vertical, AppTheme.Spacing.tiny)
                    .background(Capsule().fill(.black.opacity(0.28)))
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
            }

            Spacer()

            if let network = metadata.network, !network.isEmpty {
                Text(network.uppercased())
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .kerning(1.1)
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            }
        }
    }

    private var watchedLabel: String {
        guard let date = metadata.watchedDateText else { return "WATCHED" }
        return "WATCHED · \(date.uppercased())"
    }

    @MainActor
    func renderToImage() -> NSImage? {
        renderToNSImage(width: Self.cardSize.width, height: Self.cardSize.height)
    }
}
