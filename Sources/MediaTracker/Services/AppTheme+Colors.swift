import SwiftUI

extension AppTheme {
    struct Colors {
        @MainActor
        static var accent: Color {
            AppThemeCoordinator.shared.accent
        }

        @MainActor
        static func background(for colorScheme: ColorScheme) -> Color {
            AppThemeCoordinator.shared.background(for: colorScheme)
        }

        @MainActor
        static func surface(for colorScheme: ColorScheme) -> Color {
            AppThemeCoordinator.shared.surface(for: colorScheme)
        }

        @MainActor
        static func cardFill(for colorScheme: ColorScheme) -> Color {
            AppThemeCoordinator.shared.cardFill(for: colorScheme)
        }

        /// Neutral background for DetailView — ignores the theme palette tint.
        @MainActor
        static func neutralBackground(for colorScheme: ColorScheme) -> Color {
            AppThemeCoordinator.shared.neutralBackground(for: colorScheme)
        }

        /// Neutral card fill for DetailView — ignores the palette accent.
        @MainActor
        static func neutralCardFill(for colorScheme: ColorScheme) -> Color {
            AppThemeCoordinator.shared.neutralCardFill(for: colorScheme)
        }

        // MARK: - Semantic Surface Fills

        /// Barely visible background — ghost fills, very subtle tints
        @MainActor
        static func surfaceGhost(for colorScheme: ColorScheme) -> Color {
            let alpha: Double = AppThemeCoordinator.shared.increaseContrast
                ? (colorScheme == .dark ? 0.10 : 0.07)
                : (colorScheme == .dark ? 0.04 : 0.02)
            return Color.primary.opacity(alpha)
        }

        /// Subtle card fills — list rows, grid cells
        @MainActor
        static func surfaceSubtle(for colorScheme: ColorScheme) -> Color {
            let alpha: Double = AppThemeCoordinator.shared.increaseContrast
                ? (colorScheme == .dark ? 0.14 : 0.10)
                : (colorScheme == .dark ? 0.06 : 0.04)
            return Color.primary.opacity(alpha)
        }

        /// Muted fills — hover states, active areas
        @MainActor
        static func surfaceMuted(for colorScheme: ColorScheme) -> Color {
            let alpha: Double = AppThemeCoordinator.shared.increaseContrast
                ? (colorScheme == .dark ? 0.18 : 0.14)
                : (colorScheme == .dark ? 0.08 : 0.06)
            return Color.primary.opacity(alpha)
        }

        // MARK: - Semantic Strokes

        /// Default border — inactive, resting state
        @MainActor
        static func strokeDefault(for colorScheme: ColorScheme) -> Color {
            let alpha: Double = AppThemeCoordinator.shared.increaseContrast
                ? (colorScheme == .dark ? 0.28 : 0.24)
                : (colorScheme == .dark ? 0.08 : 0.06)
            return Color.primary.opacity(alpha)
        }

        /// Stronger outline for hovered interactive surfaces.
        @MainActor
        static func strokeHover(for colorScheme: ColorScheme) -> Color {
            let alpha: Double = AppThemeCoordinator.shared.increaseContrast
                ? (colorScheme == .dark ? 0.42 : 0.38)
                : (colorScheme == .dark ? 0.16 : 0.12)
            return Color.primary.opacity(alpha)
        }

        /// Semantic genre→color mapping shared by DiscoveryCard and ScopedInsightsHeader.
        /// Falls back to the passed-in default when the genre isn't recognized.
        static func genreColor(for genre: String, default defaultColor: Color) -> Color {
            switch genre {
            case "Action", "Adventure": return .orange
            case "Comedy": return .yellow
            case "Drama": return .blue
            case "Sci-Fi", "Science Fiction", "Fantasy": return .purple
            case "Horror", "Thriller": return .red
            case "Mystery", "Crime": return .indigo
            case "Documentary": return .gray
            case "Animation": return .pink
            case "Family": return .green
            default: return defaultColor
            }
        }

        /// Hover border — interactive elements on hover
        /// Accent-colored border — selected, active, themed elements
        // MARK: - Semantic Shadows

        /// Ambient shadow — resting cards, subtle depth
        @MainActor
        static func shadowAmbient(for colorScheme: ColorScheme) -> Color {
            .black.opacity(colorScheme == .dark ? 0.15 : 0.05)
        }

        /// Elevated shadow — hovered cards, floating elements
        @MainActor
        static func shadowElevated(for colorScheme: ColorScheme) -> Color {
            .black.opacity(colorScheme == .dark ? 0.2 : 0.08)
        }

        // MARK: - Status Colors

        /// Watched / completed status
        @MainActor
        static func statusWatched(for colorScheme: ColorScheme) -> Color {
            Color.semanticGreen(for: colorScheme)
        }
    }
}
