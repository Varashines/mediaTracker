import SwiftUI

struct SectionHeader: View {
    let title: String
    let icon: String?
    let iconColor: Color
    var subtitle: String? = nil
    /// Observable scroll state for the progress bar. Passed by reference so the
    /// header body does not re-evaluate on every progress tick — only the
    /// `ScrollProgressBar` leaf reads `state.progress`.
    var progressState: CarouselScrollState? = nil
    var showDivider: Bool = false
    var trailingAccessory: (() -> AnyView)? = nil
    @Environment(\.colorScheme) private var colorScheme
    
    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            HStack(spacing: AppTheme.Spacing.small) {
                if let icon = icon {
                    Image(systemName: icon)
                        .foregroundStyle(iconColor)
                        .font(AppTheme.Font.title2)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(AppTheme.Font.title)
                    
                    if let subtitle = subtitle {
                        Text(subtitle)
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                            .kerning(1.0)
                    }
                }
                
                Spacer()
                
                if let trailingAccessory {
                    trailingAccessory()
                }
                
                if let progressState {
                    ScrollProgressBar(state: progressState)
                        .padding(.trailing, AppTheme.Spacing.small)
                }
            }
            .padding(.horizontal, AppTheme.Spacing.pageMargin)
            
            if showDivider {
                Divider()
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .padding(.top, AppTheme.Spacing.micro)
            }
        }
    }
}

/// 4 pt progress bar leaf. Reads `state.progress` itself so the enclosing
/// header body is not invalidated on every 2% scroll tick.
private struct ScrollProgressBar: View {
    let state: CarouselScrollState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let progress = state.progress
        let itemWidth: CGFloat = 45
        let scrollableTrackWidth: CGFloat = 150 - itemWidth

        ZStack(alignment: .leading) {
            Capsule()
                .fill(AppTheme.Colors.surfaceGhost(for: colorScheme))
                .frame(height: AppTheme.Spacing.micro)

            Capsule()
                .fill(AppTheme.Colors.accent.gradient)
                .frame(width: itemWidth, height: AppTheme.Spacing.micro)
                .offset(x: progress * scrollableTrackWidth)
                .animation(.easeOut, value: progress)
        }
        .frame(width: 150, height: AppTheme.Spacing.micro)
    }
}

#Preview("Section Header") {
    VStack(spacing: 20) {
        SectionHeader(title: "Top Genres", icon: "sparkles", iconColor: .indigo)
        SectionHeader(title: "Coming Soon", icon: "calendar", iconColor: .orange, subtitle: "Next 30 Days")
    }
    .padding()
}
