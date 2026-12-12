import SwiftUI
import SwiftData

struct PosterView: View {
    let item: MediaItem
    let themeColor: Color
    var posterOptions: [String] = []
    var hasLoadedPosterOptions = false
    var isLoadingPosterOptions = false
    var onRequestPosterOptions: (() -> Void)? = nil
    var isCustomPoster: Bool = false
    var onSelectPoster: ((String) -> Void)? = nil
    var onResetPoster: (() -> Void)? = nil

    private let posterFrame = CGSize(width: 260, height: 390)
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false
    @State private var showPicker = false

    var body: some View {
        if let urlString = item.effectivePosterURL, let url = URL(string: urlString) {
            ZStack {
                RadialGradient(
                    colors: [
                        themeColor.opacity(0.42),
                        themeColor.opacity(0.16),
                        .clear
                    ],
                    center: .center,
                    startRadius: 10,
                    endRadius: 220
                )
                .frame(width: posterFrame.width * 1.38, height: posterFrame.height * 1.26)
                .drawingGroup()
                .allowsHitTesting(false)

                CachedImage(url: url, targetSize: .thumbMedium, priority: .normal, themeColor: themeColor) { _ in
                } placeholder: {
                        Rectangle().fill(Color.secondary.opacity(0.1))
                            .overlay {
                                Image(systemName: item.type == .movie ? "film" : "tv")
                                    .foregroundStyle(AppTheme.Colors.accent)
                                    .font(AppTheme.Font.title2)
                            }
                }
                .aspectRatio(contentMode: .fill)
                .frame(width: posterFrame.width, height: posterFrame.height)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 14, x: 0, y: 10)
                 .if(!AppThemeCoordinator.isReducingVisualEffects) {
                     $0.shadow(color: themeColor.opacity(colorScheme == .dark ? 0.18 : 0.09), radius: 20, x: 0, y: 6)
                 }
                 .overlay(
                     RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                         .stroke(Color.black.opacity(0.42), lineWidth: 1.2)
                 )
                 .overlay(
                     RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                         .stroke(
                             LinearGradient(
                                 colors: [
                                     themeColor.opacity(isHovering ? 0.55 : 0.08),
                                     themeColor.opacity(isHovering ? 0.25 : 0.04)
                                 ],
                                 startPoint: .topLeading,
                                 endPoint: .bottomTrailing
                             ),
                             lineWidth: isHovering ? 1.5 : 0.5
                         )
                 )
                 .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovering)
                .overlay(alignment: .topLeading) {
                    SmartBadgeView(item: item)
                        .padding(AppTheme.Spacing.medium)
                }
                .overlay(alignment: .topTrailing) {
                    if hasLoadedPosterOptions && posterOptions.count > 1 {
                        Button {
                            showPicker = true
                        } label: {
                            Image(systemName: showPicker ? "square.stack.3d.down.right.fill" : "square.stack.3d.down.right")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(showPicker ? Color.primary : .primary)
                                .padding(AppTheme.Spacing.tiny)
                                .background {
                                    if showPicker {
                                        Circle().fill(Color.primary.opacity(0.12))
                                    } else {
                                        Circle().fill(.ultraThinMaterial)
                                    }
                                }
                                .shadow(color: .black.opacity(showPicker ? 0.25 : 0.15), radius: showPicker ? 4 : 3, x: 0, y: showPicker ? 3 : 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Choose image")
                        .contentShape(Rectangle())
                        .help("Change poster")
                        // Keep the control discoverable without requiring a mouse.
                        // It was invisible until hover, so keyboard and VoiceOver
                        // users could not find the poster picker at all.
                        .opacity((isHovering || showPicker) ? 1 : 0.55)
                        .scaleEffect((isHovering || showPicker) ? 1 : 0.92)
                        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.fade), value: isHovering || showPicker)
                        .padding(AppTheme.Spacing.small)
                        .popover(isPresented: $showPicker) {
                            PosterPickerGrid(
                                options: posterOptions,
                                currentURL: item.effectivePosterURL,
                                isCustom: isCustomPoster,
                                onSelect: { url in
                                    onSelectPoster?(url)
                                    showPicker = false
                                },
                                onReset: {
                                    onResetPoster?()
                                    showPicker = false
                                }
                            )
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    RewatchMultiplierBadge(mediaID: item.id)
                        .padding(AppTheme.Spacing.small)
                }
            }
            .contentShape(Rectangle())
            .compositingGroupIfNeeded()
            .onHover { hovering in
                if hovering { onRequestPosterOptions?() }
                AppTheme.Animation.with(AppTheme.Animation.fade) {
                    isHovering = hovering
                }
            }
            // Hover is an accelerant, not the only way to discover that artwork can
            // be changed. Prefetch after the detail content has settled so the
            // first paint is not competing with the /images request, while still
            // making the control available to keyboard and VoiceOver users.
            .task {
                try? await Task.sleep(nanoseconds: 750_000_000)
                guard !Task.isCancelled else { return }
                onRequestPosterOptions?()
            }
        }
    }
}

private struct PosterPickerGrid: View {
    let options: [String]
    let currentURL: String?
    let isCustom: Bool
    let onSelect: (String) -> Void
    let onReset: () -> Void

    private let thumbnailSize = CGSize(width: 100, height: 150)
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.down.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("Select Poster")
                    .font(.system(size: 12, weight: .semibold))
                Text("·")
                    .font(AppTheme.Font.settingsSubtitle)
                    .foregroundStyle(.tertiary)
                Text("\(options.count)")
                    .font(AppTheme.Font.settingsSubtitle)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            .padding(.top, AppTheme.Spacing.medium)
            .padding(.bottom, AppTheme.Spacing.small)

            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(Array(options.enumerated()), id: \.element) { index, urlString in
                        PosterThumbnail(
                            urlString: urlString,
                            optionNumber: index + 1,
                            isSelected: urlString == currentURL,
                            size: thumbnailSize,
                            onSelect: { onSelect(urlString) }
                        )
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.medium)
            }
            .frame(maxHeight: min(CGFloat((options.count + 2) / 3) * (thumbnailSize.height + 10) + 4, 360))

            if isCustom {
                Divider()
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.micro)

                Button {
                    onReset()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10))
                        Text("Reset to default")
                            .font(AppTheme.Font.settingsSubtitle)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, AppTheme.Spacing.small)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, AppTheme.Spacing.small)
                .padding(.bottom, AppTheme.Spacing.tiny)
            }
        }
        .frame(width: 340)
    }
}

private struct PosterThumbnail: View {
    let urlString: String
    let optionNumber: Int
    let isSelected: Bool
    let size: CGSize
    let onSelect: () -> Void
    @State private var isHovered = false
    @State private var selectionPulse = false

    var body: some View {
        if let url = URL(string: urlString) {
            Button(action: selectPoster) {
                CachedImage(url: url, targetSize: .thumbTiny, priority: .low) { _ in
                } placeholder: {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                        .fill(Color.secondary.opacity(0.06))
                }
                .aspectRatio(contentMode: .fill)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small))
                .shadow(color: .black.opacity(isHovered ? 0.25 : (isSelected ? 0.15 : 0)), radius: isHovered ? 8 : (isSelected ? 4 : 0), y: isHovered ? 4 : (isSelected ? 2 : 0))
                .overlay(alignment: .bottomTrailing) {
                    if isSelected {
                        ZStack {
                            Circle()
                                .fill(AppTheme.Colors.accent)
                                .frame(width: 22, height: 22)
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(AppTheme.Colors.accent.readableForeground)
                        }
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .padding(AppTheme.Spacing.tiny)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                        .stroke(
                            isSelected ? AppTheme.Colors.accent : (isHovered ? Color.secondary.opacity(0.35) : Color.primary.opacity(0.08)),
                            lineWidth: isSelected ? 2 : 0.8
                        )
                )
                .if(!AppThemeCoordinator.isReducingVisualEffects) {
                    $0.scaleEffect(isHovered ? 1.03 : 1.0)
                        .scaleEffect(selectionPulse ? 0.92 : 1.0)
                        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
                }
                .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovered = hovering
            }
            .accessibilityLabel("Poster option \(optionNumber)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        }
    }

    private func selectPoster() {
        AppTheme.Animation.with(AppTheme.Animation.press) {
            selectionPulse = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            AppTheme.Animation.with(AppTheme.Animation.press) {
                selectionPulse = false
            }
        }
        onSelect()
    }
}

/// Glass multiplier badge displayed on the bottom-trailing corner of the poster
/// ONLY when a title has completed rewatch cycles (total completed >= 2).
/// Hidden for first-time watches and single completions.
private struct RewatchMultiplierBadge: View {
    @Query private var cycles: [WatchCycle]
    @Environment(\.colorScheme) private var colorScheme

    init(mediaID: String) {
        _cycles = Query(
            filter: #Predicate<WatchCycle> { cycle in
                cycle.mediaID == mediaID
            }
        )
    }

    var body: some View {
        let completedCount = cycles.filter { $0.isComplete || $0.state == .completed }.count
        if completedCount > 1 {
            Text("×\(completedCount)")
                .font(AppTheme.Font.caption)
                .foregroundStyle(.white)
                .padding(.horizontal, AppTheme.Spacing.tiny)
                .padding(.vertical, 3.5)
            .background {
                Capsule()
                    .fill(Color.black.opacity(0.65))
            }
            .overlay {
                Capsule()
                    .stroke(Color.white.opacity(0.25), lineWidth: 0.8)
            }
            .shadow(color: Color.black.opacity(0.4), radius: 4, y: 2)
            .help("Watched \(completedCount) times")
            .accessibilityLabel("Rewatched \(completedCount) times")
        }
    }
}
