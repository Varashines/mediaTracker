import SwiftUI

/// UI Standardization - Centralized Design System
struct AppTheme {
    /// Canonical spacing scale: 4 · 8 · 12 · 16 · 20 · 24 · 32 · 40.
    /// The old 6/10/14/25/35 one-offs were folded into the nearest step.
    struct Spacing {
        static let micro: CGFloat = 4
        static let tiny: CGFloat = 8
        static let small: CGFloat = 12
        static let medium: CGFloat = 16
        static let grid: CGFloat = 20
        static let large: CGFloat = 24
        static let xLarge: CGFloat = 32
        static let pageMargin: CGFloat = 40
    }

    /// Canonical radii: 4 · 8 · 12 · 20 · 24.
    struct Radius {
        static let micro: CGFloat = 4
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 20
        static let card: CGFloat = 24
    }

    enum ShareCard {
        static let titleBase = Color(red: 0.055, green: 0.075, blue: 0.13)
        static let recapBase = Color(red: 0.075, green: 0.055, blue: 0.14)
        static let passportBase = Color(red: 0.045, green: 0.105, blue: 0.12)
        static let textureOpacity: CGFloat = 0.045
    }

    /// Semantic dimensions for the app's major window and content layouts.
    struct Layout {
        static let settingsMinimumWidth: CGFloat = 560
        static let settingsIdealWidth: CGFloat = 600
        static let settingsMaximumWidth: CGFloat = 640
        static let settingsIdealHeight: CGFloat = 680

        static func pageMargin(for availableWidth: CGFloat) -> CGFloat {
            switch availableWidth {
            case ..<1_000: return Spacing.large
            case 1_000..<1_500: return Spacing.pageMargin
            default: return Spacing.pageMargin * 1.5
            }
        }
    }

    struct Kerning {
        static let tight: CGFloat = 0.8
        static let normal: CGFloat = 1.0
        static let wide: CGFloat = 1.2
    }

    struct Font {
        // Display sizes
        static let heroTitle = SwiftUI.Font.system(size: 60, weight: .heavy, design: .rounded)
        static let largeTitle = SwiftUI.Font.system(size: 40, weight: .heavy, design: .rounded)

        // Title sizes
        static let title = SwiftUI.Font.system(size: 28, weight: .bold, design: .rounded)
        static let titleLarge = SwiftUI.Font.system(size: 26, weight: .bold, design: .rounded)
        static let title2 = SwiftUI.Font.system(size: 24, weight: .bold, design: .rounded)
        static let title3 = SwiftUI.Font.system(size: 20, weight: .bold, design: .rounded)

        // Heading / subtitle
        static let subtitle = SwiftUI.Font.system(size: 16, weight: .bold, design: .rounded)
        static let heading = SwiftUI.Font.system(size: 14, weight: .semibold, design: .rounded)

        // Body sizes - editorial / clean cinematic readability
        static let bodyMedium = SwiftUI.Font.system(size: 15, weight: .medium, design: .default)
        static let body = SwiftUI.Font.system(size: 13, weight: .regular, design: .default)
        static let bodyBold = SwiftUI.Font.system(size: 13, weight: .semibold, design: .default)

        // Label / caption sizes
        static let label = SwiftUI.Font.system(size: 12, weight: .regular, design: .default)
        static let caption = SwiftUI.Font.system(size: 11, weight: .bold, design: .rounded)
        static let caption2 = SwiftUI.Font.system(size: 10, weight: .semibold, design: .rounded)

        // Small sizes
        static let small = SwiftUI.Font.system(size: 9, weight: .semibold, design: .rounded)
        static let smallBold = SwiftUI.Font.system(size: 9, weight: .bold, design: .rounded)
        static let tiny = SwiftUI.Font.system(size: 8, weight: .bold, design: .rounded)
        static let badge = SwiftUI.Font.system(size: 7.5, weight: .semibold, design: .rounded)

        static let labelStrong = SwiftUI.Font.system(size: 12, weight: .semibold)
        static let bodyLarge = SwiftUI.Font.system(size: 18, weight: .regular)
        static let bodyLargeBold = SwiftUI.Font.system(size: 18, weight: .bold)

        // Settings
        static let settingsSectionHeader = SwiftUI.Font.system(size: 14, weight: .semibold, design: .rounded)
        static let settingsRowTitle = SwiftUI.Font.system(size: 14, weight: .medium, design: .rounded)
        static let settingsSubtitle = SwiftUI.Font.system(size: 11, weight: .regular, design: .default)

        // Monospaced & Tech / Film Slate metadata
        static let mono = SwiftUI.Font.system(size: 9, weight: .regular, design: .monospaced)
        static let monoCaption = SwiftUI.Font.system(size: 11, weight: .semibold, design: .monospaced)
        /// Expressive metadata chip token (e.g. S02E08, 4K, 120m, 2026)
        static let metadataChip = SwiftUI.Font.system(size: 10.5, weight: .bold, design: .monospaced)

        // Settings
        static let titleMedium = SwiftUI.Font.system(size: 18, weight: .semibold, design: .rounded)

        // Artwork placeholders (icons, not text)
        static let mediaPlaceholderIcon = SwiftUI.Font.system(size: 26)
        static let posterFallbackIcon = SwiftUI.Font.system(size: 30)


        // Repeated ad-hoc stacks, promoted so call sites stop re-spelling them.
        // Values are unchanged; this is a naming pass, not a resize.
        static let captionStrong = SwiftUI.Font.system(size: 10, weight: .bold)
        static let captionBold = SwiftUI.Font.system(size: 11, weight: .bold)
        static let caption2Bold = SwiftUI.Font.system(size: 10, weight: .bold, design: .rounded)
        static let monoSmallBold = SwiftUI.Font.system(size: 9, weight: .bold, design: .monospaced)
        static let monoBadge = SwiftUI.Font.system(size: 10, weight: .bold, design: .monospaced)
        static let monoBadgeBlack = SwiftUI.Font.system(size: 10, weight: .black, design: .monospaced)

        // Stats / numeric values
        static let statValue = SwiftUI.Font.system(size: 26, weight: .bold, design: .rounded).monospacedDigit()
    }

    struct ShadowConfig {
        let color: Color
        let radius: CGFloat
        let x: CGFloat
        let y: CGFloat
    }

    struct Shadow {
        static let card = ShadowConfig(color: .black.opacity(0.15), radius: 6, x: 0, y: 2)
        static let cardHover = ShadowConfig(color: .black.opacity(0.18), radius: 10, x: 0, y: 5)
        static let elevated = ShadowConfig(color: .black.opacity(0.2), radius: 12, x: 0, y: 4)
    }

    struct Animation {
        static let springSnappy: SwiftUI.Animation = .spring(response: 0.3, dampingFraction: 0.7)
        static let springGentle: SwiftUI.Animation = .spring(response: 0.6, dampingFraction: 0.8)
        static let easeInOut: SwiftUI.Animation = .easeInOut(duration: 0.25)
        static let microInteraction: SwiftUI.Animation = .spring(response: 0.2, dampingFraction: 0.65)
        static let gridSettle: SwiftUI.Animation = .spring(response: 0.28, dampingFraction: 0.86)
        static let sleepTransition: SwiftUI.Animation = .easeInOut(duration: 0.6)
        /// Wake is deliberately quicker than sleep. Falling asleep is a mood; coming
        /// back should feel immediate, and a long reverse fade read as the app waking
        /// up slowly rather than responding to the click.
        static let wakeTransition: SwiftUI.Animation = .easeOut(duration: 0.24)
        static let chartReveal: SwiftUI.Animation = .easeOut(duration: 0.8)

        /// Opacity-only crossfades. Cheap, non-vestibular, safe to run even when
        /// Reduce Motion is on, so these intentionally stay unconditional.
        static let hoverFade: SwiftUI.Animation = .easeInOut(duration: 0.14)
        static let fade: SwiftUI.Animation = .easeInOut(duration: 0.2)

        /// Transform-driven motion. Route these through `adaptive`/`with` so
        /// Reduce Motion suppresses the movement but keeps the state change.
        static let press: SwiftUI.Animation = .spring(response: 0.25, dampingFraction: 0.5)
        static let pop: SwiftUI.Animation = .spring(response: 0.35, dampingFraction: 0.5)
        static let toolbarPop: SwiftUI.Animation = .spring(response: 0.4, dampingFraction: 0.5)
        static let readerExpand: SwiftUI.Animation = .spring(response: 0.3, dampingFraction: 0.85)
        static let banner: SwiftUI.Animation = .spring(response: 0.4, dampingFraction: 0.7)
        static let bannerSettle: SwiftUI.Animation = .spring(response: 0.45, dampingFraction: 0.75)

        /// Looping motion. Always suppress under Reduce Motion — these are the
        /// strongest vestibular triggers in the app.
        static let pulseLoop: SwiftUI.Animation = .linear(duration: 2.2).repeatForever(autoreverses: true)
        static let shimmerLoop: SwiftUI.Animation = .linear(duration: 1.5).repeatForever(autoreverses: false)
        static let breatheLoop: SwiftUI.Animation = .easeInOut(duration: 1.2).repeatForever(autoreverses: true)

        /// Per-index stagger for list entrances, e.g. `banner.stagger(3)`.
        static func stagger(_ index: Int, step: Double = 0.04) -> SwiftUI.Animation {
            banner.delay(Double(index) * step)
        }

        @MainActor
        static func adaptive(_ animation: SwiftUI.Animation) -> SwiftUI.Animation? {
            AppThemeCoordinator.isReducingVisualEffects ? nil : animation
        }

        @MainActor
        static func with(_ animation: SwiftUI.Animation, _ body: () -> Void) {
            if AppThemeCoordinator.isReducingVisualEffects {
                body()
            } else {
                SwiftUI.withAnimation(animation) { body() }
            }
        }
    }

    struct Thumbnail {
        static let tiny = CGSize(width: 80, height: 120)
        static let small = CGSize(width: 160, height: 240)
        static let medium = CGSize(width: 400, height: 600)
        static let large = CGSize(width: 800, height: 1200)
        static let backdropCompact = CGSize(width: 400, height: 226)
        static let networkLogo = CGSize(width: 100, height: 50)
        /// ~2× of a ≤190×38pt title-logo frame on landscape cards. Must match
        /// every CW/ForYou logo `CachedImage` + prewarm `targetSize` (cache key).
        static let cardLogo = CGSize(width: 380, height: 90)
        static let titleLogoLarge = CGSize(width: 780, height: 185)
    }

    /// Standardized icon sizes
    struct Icon {
        static let small = SwiftUI.Font.system(size: 11, weight: .medium)
        static let medium = SwiftUI.Font.system(size: 14, weight: .medium)
    }

    struct Gradient {
        static func surfaceTint(_ color: Color, for scheme: ColorScheme) -> SwiftUI.Gradient {
            SwiftUI.Gradient(colors: [
                color.opacity(scheme == .dark ? 0.15 : 0.1),
                color.opacity(scheme == .dark ? 0.05 : 0.02)
            ])
        }
    }
}
