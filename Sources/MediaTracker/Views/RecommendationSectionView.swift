import SwiftUI

struct RecommendationSectionView: View {
    let recommendations: [MooreMetricsRecommendation]
    let themeColor: Color
    var onSelected: ((String) -> Void)? = nil

    var body: some View {
        AnimatedCarousel(items: recommendations) { rec in
            RecommendationCard(rec: rec, themeColor: themeColor) {
                onSelected?(rec.name)
            }
        }
    }
}

struct RecommendationCard: View {
    let rec: MooreMetricsRecommendation
    let themeColor: Color
    var action: (() -> Void)? = nil

    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        Button {
            action?()
        } label: {
            cardContent
        }
        .buttonStyle(.interactive)
    }

    @ViewBuilder
    private var cardContent: some View {
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)

        VStack(alignment: .leading, spacing: 0) {
            // Header: name + match badge
            HStack(alignment: .top) {
                Text(rec.name)
                    .font(AppTheme.Font.subtitle)
                    .lineLimit(2)
                    .foregroundStyle(.primary)

                Spacer()

                Text(String(format: "%.0f%%", rec.score * 100))
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(accent)
                    .padding(.horizontal, AppTheme.Spacing.tiny)
                    .padding(.vertical, AppTheme.Spacing.micro)
                    .background(accent.opacity(0.12))
                    .clipShape(Capsule())
            }

            Spacer(minLength: 6)

            // Reason / characteristics (2 lines)
            Text(rec.reason)
                .font(AppTheme.Font.body)
                .lineLimit(2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 8)

            // Bottom accent bar
            RoundedRectangle(cornerRadius: AppTheme.Radius.micro)
                .fill(
                    LinearGradient(
                        colors: [accent, accent.opacity(0.3)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 3)
        }
        .padding(AppTheme.Spacing.medium)
        .frame(width: 220, height: 120)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous))
        .overlay(borderOverlay(accent: accent))
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous))
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
            .fill(AppTheme.Colors.surfaceGhost(for: colorScheme))
    }

    private func borderOverlay(accent: Color) -> some View {
        RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
            .stroke(
                LinearGradient(
                    colors: [accent.opacity(0.2), AppTheme.Colors.strokeDefault(for: colorScheme)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.5
            )
    }
}
