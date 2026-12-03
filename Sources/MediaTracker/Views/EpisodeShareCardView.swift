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
    /// The overview is optional so the card can stay compact for quick shares.
    var showsOverview = true

    private static let width: CGFloat = 400
    private static let compactHeight: CGFloat = 480
    private static let expandedHeight: CGFloat = 560

    /// 4:5 without the overview, slightly taller when the blurb is shown. The
    /// old fixed 700pt card looked empty once the overview was removed.
    static func cardSize(showsOverview: Bool, hasOverview: Bool) -> CGSize {
        CGSize(width: width, height: (showsOverview && hasOverview) ? expandedHeight : compactHeight)
    }

    var cardSize: CGSize {
        Self.cardSize(showsOverview: showsOverview, hasOverview: !metadata.overview.isEmpty)
    }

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
        VStack(spacing: 0) {
            headerBar

            VStack(alignment: .leading, spacing: 12) {
                Text(metadata.seriesTitle.uppercased())
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .kerning(1.6)
                    .foregroundStyle(metadata.themeColor.highContrastAccent(colorScheme: .dark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                artwork

                Text(metadata.episodeName)
                    .font(.system(size: metadata.episodeName.count > 42 ? 20 : 24, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                metadataRow

                if showsOverview, !metadata.overview.isEmpty {
                    Text(metadata.overview)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineSpacing(3)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 16)

            Spacer(minLength: 8)

            footer
        }
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .frame(width: cardSize.width, height: cardSize.height)
        .background {
            ShareCardBackdrop(
                style: .recap,
                accent: metadata.themeColor,
                secondary: metadata.secondaryColor ?? metadata.themeColor
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            metadata.themeColor.opacity(0.80),
                            Color.white.opacity(0.40),
                            (metadata.secondaryColor ?? metadata.themeColor).opacity(0.60),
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

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            HStack(spacing: 8) {
                if let appIcon = NSImage(named: "AppIcon") {
                    Image(nsImage: appIcon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: metadata.themeColor.opacity(0.4), radius: 4, x: 0, y: 2)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(metadata.themeColor.opacity(0.18))
                            .frame(width: 24, height: 24)
                        Image(systemName: "sparkles.tv")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(metadata.themeColor)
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
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(metadata.themeColor.opacity(0.32))
                    .overlay(Capsule().stroke(metadata.themeColor.opacity(0.65), lineWidth: 0.8))
            )
        }
    }

    // MARK: - Artwork

    private var artwork: some View {
        CachedImage(url: resolvedArtworkURL, targetSize: nil) { _ in
        } placeholder: {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(metadata.themeColor.opacity(0.15))
                .overlay(
                    Image(systemName: "sparkles.tv")
                        .font(.system(size: 40))
                        .foregroundStyle(metadata.themeColor.opacity(0.4))
                )
        }
        .aspectRatio(contentMode: .fill)
        .frame(width: cardSize.width - 32, height: 207)
        .clipped()
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [.clear, .black.opacity(0.35)],
                startPoint: .center,
                endPoint: .bottom
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.40), metadata.themeColor.opacity(0.30), Color.white.opacity(0.15)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: metadata.themeColor.opacity(0.55), radius: 24, x: 0, y: 12)
        .shadow(color: .black.opacity(0.65), radius: 12, x: 0, y: 6)
    }

    // MARK: - Metadata

    private var metadataRow: some View {
        HStack(spacing: 8) {
            if let airDate = metadata.airDateText {
                Text(airDate.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .kerning(0.8)
                    .foregroundStyle(.white.opacity(0.82))
            }

            if metadata.airDateText != nil && metadata.runtimeText != nil {
                Text("·")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }

            if let runtime = metadata.runtimeText {
                Text(runtime.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .kerning(0.8)
                    .foregroundStyle(.white.opacity(0.82))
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
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.semanticGreen(for: .dark).opacity(0.35)))
                .overlay(Capsule().stroke(Color.semanticGreen(for: .dark).opacity(0.65), lineWidth: 1))
            } else {
                Text("NOT WATCHED YET")
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .kerning(1.0)
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(.white.opacity(0.10)))
                    .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 1))
            }

            Spacer()

            if let network = metadata.network, !network.isEmpty {
                Text(network.uppercased())
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .kerning(1.1)
                    .foregroundStyle(.white.opacity(0.75))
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
        renderToNSImage(width: cardSize.width, height: cardSize.height)
    }
}
