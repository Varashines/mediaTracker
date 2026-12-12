import SwiftUI

enum DiscoveryCardStyle {
    case logo, text
}

struct DiscoveryCard: View {
    let node: DiscoveryNode
    let style: DiscoveryCardStyle
    var baseColor: Color = .gray
    /// Optional override for the hover badge text (defaults to the node count).
    var badgeValue: String? = nil
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) var colorScheme

    private var themeColor: Color {
        if style == .logo {
            if let hex = node.themeColorHex, let color = Color(hex: hex) {
                return color
            }
            return Color(white: 0.3)
        }
        if baseColor == .indigo {
            return AppTheme.Colors.genreColor(for: node.name, default: baseColor)
        }
        return baseColor
    }

    var body: some View {
        Button(action: action) {
            let cornerRadius: CGFloat = style == .logo ? AppTheme.Radius.medium : AppTheme.Radius.large

            ZStack {
                if style == .logo {
                    logoCard(cornerRadius: cornerRadius)
                    logoContent
                } else {
                    textCard(cornerRadius: cornerRadius)
                    textContent
                }
            }
            .frame(height: style == .logo ? 90 : 60)
        }
        .buttonStyle(.plain)
        // Shadow/scale only while not reducing effects. Must be unconditionally
        // present (not gated on isHovered) so SwiftUI can interpolate hover.
        // Gating the whole modifier made hover pop with no animation.
        .if(!AppThemeCoordinator.isReducingVisualEffects) { view in
            view.scaleEffect(isHovered ? 1.02 : 1.0)
                .shadow(color: isHovered ? themeColor.opacity(colorScheme == .dark ? 0.12 : 0.15) : .clear, radius: isHovered ? 8 : 0, y: isHovered ? 4 : 0)
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
        }
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(node.name), \(node.count) items")
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func logoCard(cornerRadius: CGFloat) -> some View {
        let baseCardColor = AppTheme.Colors.cardFill(for: colorScheme)
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(baseCardColor)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(themeColor.opacity(isHovered ? 0.16 : 0.08))
                    .strokeBorder(
                        AppTheme.Colors.strokeDefault(for: colorScheme),
                        lineWidth: 0.8
                    )
            }
    }

    @ViewBuilder
    private func textCard(cornerRadius: CGFloat) -> some View {
        let bg = themeColor.opacity(colorScheme == .dark ? (isHovered ? 0.10 : 0.06) : (isHovered ? 0.14 : 0.08))
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(bg)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(
                        AppTheme.Colors.strokeDefault(for: colorScheme),
                        lineWidth: 0.8
                    )
            }
    }

    @ViewBuilder
    private var logoContent: some View {
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
        ZStack(alignment: .topTrailing) {
            ZStack {
                if let logo = node.logoPath, let urlString = APIClient.tmdbImageURL(path: logo, size: "w300"), let url = URL(string: urlString) {
                    ZStack {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous)
                            .fill(Color.white)
                            .shadow(color: AppTheme.Colors.shadowElevated(for: colorScheme), radius: 2, y: 1)

                        CachedImage(url: url, targetSize: .networkLogo, priority: .low) { _ in } placeholder: {
                            RoundedRectangle(cornerRadius: AppTheme.Radius.micro)
                                .fill(Color.secondary.opacity(0.08))
                        }
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 75, height: 32)
                        .padding(AppTheme.Spacing.micro)
                    }
                    .frame(width: 85, height: 40)
                    .opacity(isHovered ? 0.0 : 1.0)
                    .scaleEffect(isHovered ? 0.95 : 1.0)

                    Text(node.name)
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .opacity(isHovered ? 1.0 : 0.0)
                } else {
                    Text(node.name)
                        .font(AppTheme.Font.subtitle)
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, AppTheme.Spacing.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isHovered {
                Text(badgeValue ?? "\(node.count)")
                    .font(AppTheme.Font.small.monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(accent.opacity(0.8))
                    .padding(.horizontal, AppTheme.Spacing.micro)
                    .padding(.vertical, 2.5)
                    .background(themeColor.opacity(colorScheme == .dark ? 0.12 : 0.05))
                    .clipShape(Capsule())
                    .padding(AppTheme.Spacing.tiny)
            }
        }
    }

    @ViewBuilder
    private var textContent: some View {
        let accent = themeColor.highContrastAccent(colorScheme: colorScheme)
        HStack(spacing: 0) {
            Text(node.name)
                .font(AppTheme.Font.subtitle)
                .foregroundStyle(accent)
                .lineLimit(1)
                .truncationMode(.tail)

            if isHovered {
                Spacer(minLength: 4)
                Text(badgeValue ?? "\(node.count)")
                    .font(AppTheme.Font.label.monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: isHovered ? .leading : .center)
        .padding(.horizontal, AppTheme.Spacing.medium)
    }
}
