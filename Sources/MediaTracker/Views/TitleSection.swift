import SwiftUI
import SwiftData

/// Solid matte accent capsule with a guaranteed contrasting foreground.
private struct UpcomingEpisodePillSurface: View {
    let color: Color

    var body: some View {
        let shape = Capsule()
        shape
            .fill(color)
            .overlay(
                shape.stroke(
                    color.readableForeground.opacity(0.18),
                    lineWidth: 0.8
                )
            )
            .shadow(color: color.opacity(0.24), radius: 5, x: 0, y: 2)
    }
}

struct TitleSection: View {
    let item: MediaItem
    let themeColor: Color
    let watchProviders: [WatchProviderResult]
    var onStatusChange: ((MediaState?) -> Void)?
    var logoOptions: [String] = []
    var hasLoadedLogoOptions = false
    var isLoadingLogoOptions = false
    var onRequestLogoOptions: (() -> Void)? = nil
    var isCustomLogo: Bool = false
    var onSelectLogo: ((String) -> Void)? = nil
    var onResetLogo: (() -> Void)? = nil
    var onMoodChanged: ((Mood?) -> Void)? = nil
    var accentColor: Color? = nil
    var bgAccentColor: Color? = nil
    @Environment(\.colorScheme) var colorScheme


    @AppStorage(AppPreference.useTitleLogos.rawValue) private var useTitleLogos = true
    @State private var isLogoLight = false
    @State private var isLogosHovering = false
    @State private var showLogoPicker = false
    @State private var showMoodPicker = false

    private func cleanProviderName(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("netflix") { return "NETFLIX" }
        if lower.contains("disney") { return "DISNEY+" }
        if lower.contains("hotstar") { return "HOTSTAR" }
        if lower.contains("prime video") || lower.contains("amazon prime") { return "PRIME VIDEO" }
        if lower.contains("apple tv") { return "APPLE TV+" }
        if lower.contains("hulu") { return "HULU" }
        if lower.contains("max") || lower.contains("hbo") { return "MAX" }
        if lower.contains("paramount") { return "PARAMOUNT+" }
        if lower.contains("peacock") { return "PEACOCK" }
        if lower.contains("crunchyroll") { return "CRUNCHYROLL" }
        if lower.contains("zee5") { return "ZEE5" }
        if lower.contains("sony") { return "SONYLIV" }
        if lower.contains("jio") { return "JIOCINEMA" }
        return name.uppercased()
    }

    private func providersText(_ providers: [WatchProviderResult]) -> String {
        let names = providers.map { cleanProviderName($0.name) }
        guard !names.isEmpty else { return "" }
        if names.count == 1 {
            return names[0]
        } else if names.count == 2 {
            return "\(names[0]) & \(names[1])"
        } else {
            return names.joined(separator: ", ")
        }
    }

    private func formatUpcomingDate(_ date: Date, isMovie: Bool) -> String {
        let now = Date()
        let calendar = Calendar.current

        if isMovie {
            if calendar.isDateInToday(date) {
                return "Releasing today"
            } else if calendar.isDateInTomorrow(date) {
                return "Releasing tomorrow"
            } else if let daysUntil = calendar.dateComponents([.day], from: now, to: date).day, daysUntil <= 6 {
                let weekday = date.formatted(.dateTime.weekday(.wide))
                return "Releasing on \(weekday)"
            } else {
                return "Releasing on \(date.formatted(date: .abbreviated, time: .omitted))"
            }
        } else {
            if calendar.isDateInToday(date) {
                return "Today \(date.formatted(date: .omitted, time: .shortened))"
            } else if calendar.isDateInTomorrow(date) {
                return "Tomorrow \(date.formatted(date: .omitted, time: .shortened))"
            } else if let daysUntil = calendar.dateComponents([.day], from: now, to: date).day, daysUntil <= 6 {
                let weekday = date.formatted(.dateTime.weekday(.wide))
                return "\(weekday) \(date.formatted(date: .omitted, time: .shortened))"
            } else {
                return date.formatted(date: .abbreviated, time: .shortened)
            }
        }
    }

    var body: some View {
        if item.modelContext != nil {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
                // 1. Editorial Title & Creators
                VStack(alignment: .leading, spacing: AppTheme.Spacing.tiny) {
                    if useTitleLogos, let logoURL = item.effectiveLogoURL, let url = URL(string: logoURL) {
                        ZStack(alignment: .topTrailing) {
                            CachedImage(url: url, targetSize: .titleLogoLarge, priority: .critical) { _ in } placeholder: {
                                Text(item.title)
                                    .font(AppTheme.Font.largeTitle)
                                    .lineLimit(3)
                                    .foregroundStyle(.primary)
                            }
                            .aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 110, alignment: .leading)
                            .shadow(color: Color.black.opacity(0.3), radius: 3, y: 1)

                            if hasLoadedLogoOptions && logoOptions.count > 1 {
                                Button {
                                    showLogoPicker = true
                                } label: {
                                    Image(systemName: showLogoPicker ? "square.stack.3d.down.right.fill" : "square.stack.3d.down.right")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .padding(AppTheme.Spacing.tiny)
                                        .background {
                                            if showLogoPicker {
                                                Circle().fill(AppTheme.Colors.surfaceSubtle(for: colorScheme))
                                            } else {
                                                Circle().fill(AppThemeCoordinator.isReducingVisualEffects
                                                    ? AnyShapeStyle(AppThemeCoordinator.shared.background(for: colorScheme))
                                                    : AnyShapeStyle(.ultraThinMaterial))
                                            }
                                        }
                                        .shadow(color: .black.opacity(showLogoPicker ? 0.25 : 0.15), radius: showLogoPicker ? 4 : 3, x: 0, y: showLogoPicker ? 3 : 2)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Choose image")
                                .contentShape(Rectangle())
                                .help(isLoadingLogoOptions ? "Loading logo options" : "Change logo")
                            // Visible at rest so keyboard/VoiceOver users can find it.
                            .opacity((isLogosHovering || showLogoPicker) ? 1 : 0.55)
                                .animation(AppTheme.Animation.fade, value: isLogosHovering || showLogoPicker)
                                .padding(AppTheme.Spacing.tiny)
                                .popover(isPresented: $showLogoPicker) {
                                    LogoPickerGrid(
                                        options: logoOptions,
                                        currentURL: item.effectiveLogoURL,
                                        isCustom: isCustomLogo,
                                        onSelect: { url in
                                            onSelectLogo?(url)
                                            showLogoPicker = false
                                        },
                                        onReset: {
                                            onResetLogo?()
                                            showLogoPicker = false
                                        }
                                    )
                                }
                            }
                        }
                        .onHover { hovering in
                            if hovering { onRequestLogoOptions?() }
                            isLogosHovering = hovering
                        }
                        .task {
                            try? await Task.sleep(nanoseconds: 750_000_000)
                            guard !Task.isCancelled else { return }
                            onRequestLogoOptions?()
                        }
                    } else {
                        Text(item.title)
                            .font(AppTheme.Font.largeTitle)
                            .lineLimit(3)
                            .foregroundStyle(.primary)
                    }

                    let creators = !item.cachedCreators.isEmpty 
                        ? item.cachedCreators 
                        : (item.tvShowDetails?.creators ?? [])

                    if !creators.isEmpty {
                        Text("\(item.type == .movie ? "Directed by" : "Created by") \(creators.joined(separator: ", "))")
                            .font(AppTheme.Font.heading)
                            .foregroundStyle(.secondary)
                    }
                }

                // 2. Metadata Badges
                HStack(spacing: AppTheme.Spacing.small) {
                    let accent = accentColor ?? themeColor.highContrastAccent(colorScheme: colorScheme)
                    let bgAccent = bgAccentColor ?? themeColor.luminousAccent(colorScheme: colorScheme)
                    let upcomingAccent = AppTheme.Colors.accent
                    Text(item.type?.rawValue.uppercased() ?? "")
                        .font(AppTheme.Font.caption2)
                        .kerning(AppTheme.Kerning.wide)
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .foregroundStyle(accent)
                        .background {
                            Capsule()
                                .fill(bgAccent.opacity(colorScheme == .dark ? 0.25 : 0.30))
                        }
                        .clipShape(Capsule())
                        .overlay {
                            Capsule().stroke(accent.opacity(0.1), lineWidth: 0.5)
                        }

                    // TV uses the real local next unwatched episode. Its air date
                    // and time remain in the same pill when that episode is upcoming.
                    if item.type == .tvShow, let episode = item.tvShowDetails?.nextUnwatchedEpisode() {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                                .font(AppTheme.Font.tiny)
                            Text("UP NEXT: S\(episode.seasonNumber) E\(episode.episodeNumber)")
                                .font(AppTheme.Font.caption2.weight(.semibold))
                                .kerning(AppTheme.Kerning.wide)
                            if let nextDate = episode.airDateAsDate, nextDate > Date() {
                                Text("·")
                                    .foregroundStyle(upcomingAccent.readableForeground.opacity(0.6))
                                Text(formatUpcomingDate(nextDate, isMovie: false).uppercased())
                                    .font(AppTheme.Font.caption2.weight(.semibold))
                                    .kerning(AppTheme.Kerning.wide)
                            }
                        }
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.tiny)
                        .foregroundStyle(upcomingAccent.readableForeground)
                        .background {
                            UpcomingEpisodePillSurface(color: upcomingAccent)
                        }
                    } else {
                        // Fallback for movies or TV shows whose episodes have not loaded yet.
                        let upcomingDate: Date? = {
                            if item.type == .tvShow { return item.cachedNextAiringDate }
                            if item.type == .movie { return item.releaseDate }
                            return nil
                        }()
                        if let nextDate = upcomingDate, nextDate > Date() {
                            HStack(spacing: 4) {
                                Image(systemName: "play.fill")
                                    .font(AppTheme.Font.tiny)
                                if let epLabel = item.storedNextEpisodeLabel {
                                    Text(epLabel.uppercased())
                                        .font(AppTheme.Font.caption2.weight(.semibold))
                                        .kerning(AppTheme.Kerning.wide)
                                    Text("·")
                                        .foregroundStyle(upcomingAccent.readableForeground.opacity(0.6))
                                }
                                Text(formatUpcomingDate(nextDate, isMovie: item.type == .movie).uppercased())
                                    .font(AppTheme.Font.caption2.weight(.semibold))
                                    .kerning(AppTheme.Kerning.wide)
                            }
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                            .foregroundStyle(upcomingAccent.readableForeground)
                            .background {
                                UpcomingEpisodePillSurface(color: upcomingAccent)
                            }
                        }
                    }

                    // Watch providers — tappable to open TMDB watch page
                    if !watchProviders.isEmpty, let watchURL = watchProviders.first?.watchPageURL, let url = URL(string: watchURL) {
                        Button {
                            #if os(macOS)
                            NSWorkspace.shared.open(url)
                            #endif
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "popcorn.fill")
                                    .font(AppTheme.Font.tiny)
                                Text(providersText(watchProviders))
                                    .font(AppTheme.Font.caption2)
                                    .kerning(AppTheme.Kerning.wide)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.micro)
                            .foregroundStyle(accent)
                            .background {
                                Capsule()
                                    .fill(accent.opacity(0.12))
                            }
                            .clipShape(Capsule())
                            .overlay {
                                Capsule().stroke(accent.opacity(0.1), lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(.plain)
                        .contentShape(Capsule())
                    }
                }
                
                // 3. Unified Glass Action Bar (clustered left, hugs content —
                // no trailing void whether mood shows or not)
                GlassCard(cornerRadius: AppTheme.Radius.large) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: AppTheme.Spacing.small) {
                            StatusPicker(item: item, onChange: onStatusChange)

                            Divider().frame(height: 24).opacity(0.3)

                            TasteToggle(item: item, themeColor: themeColor)

                            if (item.taste == .love || item.taste == .like || item.state == .completed) && item.taste != .dislike || item.mood != nil {
                                Divider().frame(height: 24).opacity(0.3)

                                moodButton
                            }
                        }

                        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                            HStack(spacing: AppTheme.Spacing.large) {
                                StatusPicker(item: item, onChange: onStatusChange)

                                Divider().frame(height: 24).opacity(0.3)

                                TasteToggle(item: item, themeColor: themeColor)
                            }

                            if (item.taste == .love || item.taste == .like || item.state == .completed) && item.taste != .dislike || item.mood != nil {
                                Divider().opacity(0.3)
                                moodButton
                            }
                        }
                    }
                    .padding(.horizontal, AppTheme.Spacing.large)
                    .padding(.vertical, AppTheme.Spacing.small)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    @ViewBuilder
    private var moodButton: some View {
        let currentMood = item.mood.flatMap { Mood.normalized($0) }

        Button {
            showMoodPicker.toggle()
        } label: {
            HStack(spacing: 5) {
                if let mood = currentMood {
                    Image(systemName: mood.emoji)
                        .font(AppTheme.Font.caption2.weight(.semibold))
                        .foregroundStyle(mood.color)
                    Text(mood.rawValue)
                        .font(AppTheme.Font.caption2.weight(.bold))
                } else {
                    Image(systemName: "sparkles")
                        .font(AppTheme.Font.label)
                        .foregroundStyle(themeColor)
                    Text("Add Mood")
                        .font(AppTheme.Font.label)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(currentMood != nil ? .primary : .secondary)
            .padding(.horizontal, AppTheme.Spacing.small)
            .padding(.vertical, AppTheme.Spacing.micro)
            .background(
                Capsule()
                    .fill(currentMood != nil
                        ? currentMood!.color.opacity(colorScheme == .dark ? 0.20 : 0.12)
                        : AppTheme.Colors.surfaceSubtle(for: colorScheme))
            )
            .overlay(
                Capsule()
                    .stroke(
                        currentMood != nil
                            ? currentMood!.color.opacity(0.4)
                            : themeColor.opacity(0.25),
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .hoverScaled(.subtle)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: currentMood)
        .popover(isPresented: $showMoodPicker) {
            MoodPickerPopover(
                currentMood: currentMood,
                mediaType: item.type,
                onSelect: { mood in
                    showMoodPicker = false
                    onMoodChanged?(mood)
                },
                onClear: {
                    showMoodPicker = false
                    onMoodChanged?(nil)
                }
            )
        }
    }
}

// MARK: - Mood Picker Popover

private struct MoodPickerPopover: View {
    let currentMood: Mood?
    var mediaType: MediaType? = nil
    let onSelect: (Mood) -> Void
    let onClear: () -> Void
    @State private var hoveredMood: Mood? = nil
    @Environment(\.colorScheme) var colorScheme

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        VStack(spacing: AppTheme.Spacing.medium) {
            // Header bar
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(AppTheme.Font.caption2.weight(.bold))
                        .foregroundStyle(AppTheme.Colors.accent)
                    Text("Select Vibe")
                        .font(AppTheme.Font.label.weight(.bold))
                        .foregroundStyle(.primary)
                }

                Spacer()

                if currentMood != nil {
                    Button {
                        onClear()
                    } label: {
                        Text("Reset")
                            .font(AppTheme.Font.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, AppTheme.Spacing.tiny)
                            .padding(.vertical, AppTheme.Spacing.micro)
                            .background(Capsule().fill(AppTheme.Colors.surfaceGhost(for: colorScheme)))
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule())
                }
            }

            // 6-Vibe Grid
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Mood.moods(for: mediaType), id: \.self) { mood in
                    let isSelected = currentMood == mood
                    let isHovered = hoveredMood == mood

                    Button {
                        if isSelected {
                            onClear()
                        } else {
                            onSelect(mood)
                        }
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                Circle()
                                    .fill(mood.color.opacity(isSelected ? 0.28 : (isHovered ? 0.18 : 0.08)))
                                    .frame(width: 42, height: 42)

                                Image(systemName: mood.emoji)
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(mood.color)
                                    .scaleEffect(isHovered ? 1.18 : (isSelected ? 1.08 : 1.0))
                            }
                            .shadow(color: isSelected ? mood.color.opacity(0.4) : (isHovered ? mood.color.opacity(0.25) : .clear), radius: 6, y: 2)

                            Text(mood.rawValue)
                                .font(AppTheme.Font.caption2.weight(isSelected ? .bold : .medium))
                                .foregroundStyle(isSelected ? .primary : (isHovered ? .primary : .secondary))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.vertical, AppTheme.Spacing.tiny)
                        .padding(.horizontal, AppTheme.Spacing.micro)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .fill(isSelected ? mood.color.opacity(colorScheme == .dark ? 0.16 : 0.10) : (isHovered ? AppTheme.Colors.surfaceGhost(for: colorScheme) : Color.clear))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .stroke(
                                    isSelected ? mood.color.opacity(0.6) : (isHovered ? mood.color.opacity(0.3) : Color.clear),
                                    lineWidth: isSelected ? 1.5 : 0.5
                                )
                        )
                        .scaleEffect(isHovered ? 1.04 : 1.0)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isSelected)
                    .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
                    .onHover { hovering in
                        hoveredMood = hovering ? mood : nil
                    }
                }
            }
        }
        .padding(AppTheme.Spacing.medium)
        .frame(width: 248)
        .background {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .fill(AppTheme.Colors.surfaceGhost(for: colorScheme))
        }
    }
}

private struct LogoPickerGrid: View {
    let options: [String]
    let currentURL: String?
    let isCustom: Bool
    let onSelect: (String) -> Void
    let onReset: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private let columns = [GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.down.right")
                    .font(AppTheme.Font.caption2)
                    .foregroundStyle(.secondary)
                Text("Select Logo")
                    .font(AppTheme.Font.label.weight(.semibold))
                Text("·")
                    .font(AppTheme.Font.label)
                    .foregroundStyle(.tertiary)
                Text("\(options.count)")
                    .font(AppTheme.Font.label)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            .padding(.top, AppTheme.Spacing.medium)
            .padding(.bottom, AppTheme.Spacing.small)

            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Array(options.enumerated()), id: \.element) { index, urlString in
                        LogoThumbnail(
                            urlString: urlString,
                            optionNumber: index + 1,
                            isSelected: urlString == currentURL,
                            onSelect: { onSelect(urlString) }
                        )
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.medium)
            }
            .frame(maxHeight: min(CGFloat(options.count) * (60 + 8) + 4, 320))

            if isCustom {
                Divider()
                    .padding(.horizontal, AppTheme.Spacing.medium)
                    .padding(.vertical, AppTheme.Spacing.micro)

                Button {
                    onReset()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(AppTheme.Font.caption2)
                        Text("Reset to default")
                            .font(AppTheme.Font.caption)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, AppTheme.Spacing.small)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                            .fill(AppTheme.Colors.surfaceGhost(for: colorScheme))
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

private struct LogoThumbnail: View {
    let urlString: String
    let optionNumber: Int
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered = false
    @State private var selectionPulse = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let url = URL(string: urlString) {
            Button {
                onSelect()
            } label: {
                // A 52pt picker row does not need the full-size header logo.
                CachedImage(url: url, targetSize: .cardLogo, priority: .low) { _ in
                } placeholder: {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                        .fill(Color.secondary.opacity(0.06))
                }
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small))
                .shadow(color: .black.opacity(isHovered ? 0.12 : 0), radius: isHovered ? 6 : 0, y: isHovered ? 3 : 0)
                .overlay(alignment: .trailing) {
                    if isSelected {
                        ZStack {
                            Circle()
                                .fill(AppThemeCoordinator.isReducingVisualEffects
                                    ? AnyShapeStyle(AppThemeCoordinator.shared.background(for: colorScheme))
                                    : AnyShapeStyle(.ultraThinMaterial))
                                .frame(width: 20, height: 20)
                            Image(systemName: "checkmark")
                                .font(AppTheme.Font.caption2.weight(.bold))
                                .foregroundStyle(.primary)
                        }
                        .padding(.trailing, AppTheme.Spacing.tiny)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                        .stroke(isSelected ? Color.primary.opacity(0.25) : (isHovered ? Color.secondary.opacity(0.2) : .clear), lineWidth: isSelected ? 1.5 : 1)
                )
                .scaleEffect(isHovered ? 1.02 : 1.0)
                .scaleEffect(selectionPulse ? 0.95 : 1.0)
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
                .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovered = hovering
            }
            .accessibilityLabel("Logo option \(optionNumber)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .onChange(of: isSelected) { _, selected in
                guard selected else { return }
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
            }
        }
    }
}
