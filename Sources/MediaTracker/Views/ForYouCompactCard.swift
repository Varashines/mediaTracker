import SwiftUI

struct ForYouCompactCard: View, Equatable {
    let metadata: MediaThumbnailMetadata
    var staggerIndex: Int? = nil
    @Environment(\.isFastScrolling) private var isFastScrolling
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var hasAppeared = false

    nonisolated static func == (lhs: ForYouCompactCard, rhs: ForYouCompactCard) -> Bool {
        lhs.metadata == rhs.metadata && lhs.staggerIndex == rhs.staggerIndex
    }
    
    private let cardWidth: CGFloat = 360
    private let cardHeight: CGFloat = 180
    private let posterWidth: CGFloat = 100
    private let posterHeight: CGFloat = 150
    private let posterCornerRadius: CGFloat = AppTheme.Radius.small
    private let posterPadding: CGFloat = 14
    @State private var isLogoLight = false
    @AppStorage(AppPreference.useTitleLogos.rawValue) private var useTitleLogos = true

    var body: some View {
        ZStack(alignment: .leading) {
            // 1. Background Layer (Backdrop with Glass)
            if let backdrop = metadata.cardBackdropURL, let url = URL(string: backdrop) {
                CachedImage(url: url, targetSize: .backdropCompact, priority: .low, isFastScrolling: isFastScrolling) { _ in } placeholder: {
                    Rectangle().fill(Color.secondary.opacity(0.1))
                }
                .aspectRatio(contentMode: .fill)
                .frame(width: cardWidth, height: cardHeight)
                .brightness(isHovered ? 0.035 : 0)
                .clipped()
                .overlay(Color.black.opacity(isHovered ? 0.4 : 0.45))
            } else {
                Rectangle().fill(Color.black.opacity(0.85))
                    .frame(width: cardWidth, height: cardHeight)
            }
            
            // 2. Matching Your Taste Tag (Top Right)
            if let context = recommendationContext {
                let accent: Color = AppTheme.Colors.accent
                VStack {
                    HStack {
                        Spacer()
                        HStack(spacing: 5) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(accent)
                            Text(context.uppercased())
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(
                                    AppThemeCoordinator.isReducingVisualEffects
                                        ? AnyShapeStyle(AppTheme.Colors.cardFill(for: colorScheme))
                                        : AnyShapeStyle(.ultraThinMaterial)
                                )
                                .overlay {
                                    Capsule()
                                        .fill(accent.opacity(0.18))
                                }
                        }
                        .clipShape(Capsule())
                        .overlay {
                            Capsule().stroke(accent.opacity(0.4), lineWidth: 0.8)
                        }
                        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                        .padding(12)
                    }
                    Spacer()
                }
            }
            
            HStack(spacing: 0) {
                // 3. Poster with padding, rounded corners, hover lift + glow
                if let poster = metadata.posterURL, let url = URL(string: poster) {
                    ZStack {
                        // Poster image
                        CachedImage(url: url, targetSize: .thumbSmall, isFastScrolling: isFastScrolling) { _ in } placeholder: {
                            RoundedRectangle(cornerRadius: posterCornerRadius, style: .continuous)
                                .fill(Color.secondary.opacity(0.15))
                                .shimmering()
                        }
                        .aspectRatio(contentMode: .fill)
                        .frame(width: posterWidth, height: posterHeight)
                        .clipShape(RoundedRectangle(cornerRadius: posterCornerRadius, style: .continuous))
                    }
                    .padding(.leading, posterPadding)
                    .padding(.vertical, posterPadding)

                    // 4. Info Pane
                    VStack(alignment: .leading, spacing: 8) {
                        if useTitleLogos, let logoURL = metadata.logoURL, let url = URL(string: logoURL) {
                            CachedImage(
                                url: url,
                                targetSize: .cardLogo,
                                priority: .low,
                                isFastScrolling: isFastScrolling
                            ) { _ in } placeholder: {
                                Text(metadata.title)
                                    .font(AppTheme.Font.title3)
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                            }
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 200, maxHeight: 40, alignment: .leading)
                            // Parameterized (not `.if`) so fast-scroll toggles don't
                            // remount CachedImage and flash the title placeholder.
                            .shadow(
                                color: isFastScrolling ? .clear : .black.opacity(0.35),
                                radius: isFastScrolling ? 0 : 2,
                                y: isFastScrolling ? 0 : 1
                            )
                        } else {
                            Text(metadata.title)
                                .font(AppTheme.Font.title3)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }

                        Text(metadata.formattedMetadata)
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 20)
                    .padding(.vertical, 20)
                }
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .cardHoverChrome(radius: AppTheme.Radius.appleTV, isHovered: isHovered, suppressEffects: isFastScrolling)
        .scaleEffect(AppThemeCoordinator.isReducingVisualEffects ? 1 : (isHovered ? 1.02 : 1.0))
        .opacity(hasAppeared ? 1 : 0)
        .offset(y: AppThemeCoordinator.isReducingVisualEffects ? 0 : (hasAppeared ? 0 : 8))
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: hasAppeared)
        .onAppear {
            hasAppeared = true
        }
        .onHover { isHovered = $0 }
        .onChange(of: isFastScrolling) { _, fast in
            if fast { isHovered = false }
        }
        .if(!AppThemeCoordinator.isReducingVisualEffects) {
            $0.animation(AppTheme.Animation.hoverFade, value: isHovered)
        }
        .accessibilityLabel(metadata.title)
        .accessibilityAddTraits(.isButton)
    }

    /// Metadata-only tagline — no model fetch. Creators/cast need a live
    /// `MediaItem`, so without one this falls back to genre, same as before.
    private var recommendationContext: String? {
        if let reason = metadata.recommendationReason { return reason }
        if let firstGenre = metadata.genres.first {
            return "\(firstGenre) Selection"
        }
        return "Picked for you"
    }
}
