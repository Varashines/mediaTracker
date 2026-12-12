import SwiftUI
import SwiftData

/// A retrospection surface: titles in the library that were released on the
/// same calendar days as the current week, in previous years.
///
/// The week strip is the filter (fill = how many releases that day has, dot =
/// today). Below it, the whole week is shown grouped by day; tapping a day
/// narrows it to that day. Grid shows posters and a years-ago pill only — the
/// title appears above the pill on hover — while list keeps the title and
/// metadata visible for scanning.
@MainActor
struct ThisWeekInHistoryView: View {
    let modelContainer: ModelContainer
    var refreshID: Int = 0

    @Environment(\.colorScheme) private var scheme
    @State private var items: [MediaThumbnailMetadata] = []
    @State private var isLoading = true
    @State private var selectedDay: Date?
    @State private var layout: LayoutMode = .grid
    @State private var reloadTask: Task<Void, Never>?

    private var calendar: Calendar { .current }
    private var now: Date { Date() }

    private enum LayoutMode: String, CaseIterable, Identifiable {
        case grid, list

        var id: String { rawValue }
        var icon: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
        var label: String { self == .grid ? "Grid" : "List" }
    }

    private struct DayBucket: Identifiable {
        let date: Date
        var items: [MediaThumbnailMetadata]
        var id: Date { date }
        var count: Int { items.count }
        var isToday: Bool { Calendar.current.isDateInToday(date) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                weekStrip
                    .padding(.top, AppTheme.Spacing.large)

                HStack(spacing: AppTheme.Spacing.small) {
                    Text("Fill shows how many releases each day has · dot marks today · tap a day to filter")
                        .font(AppTheme.Font.settingsSubtitle)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if selectedDay != nil {
                        Button("Show all week") {
                            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                selectedDay = nil
                            }
                        }
                        .buttonStyle(.plain)
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(AppTheme.Colors.accent)
                    }
                }
                .padding(.top, AppTheme.Spacing.tiny)
                .padding(.bottom, AppTheme.Spacing.xLarge)

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, AppTheme.Spacing.section)
                } else if items.isEmpty {
                    emptyAllWeek
                } else {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.xLarge) {
                        ForEach(visibleBuckets) { bucket in
                            daySection(bucket)
                        }
                    }
                }
            }
            .padding(.horizontal, AppTheme.Spacing.pageMargin)
            .padding(.top, AppTheme.Spacing.large)
            .padding(.bottom, AppTheme.Spacing.section)
        }
        .adaptiveBackground()
        .task { await reload() }
        .onChange(of: MediaStateService.shared.needsFullRefreshCount) { _, _ in
            scheduleReload()
        }
        .onChange(of: MediaStateService.shared.needsSingleItemUpdateCount) { _, _ in
            scheduleReload()
        }
        .onChange(of: refreshID) { _, _ in
            scheduleReload()
        }
        .onDisappear {
            reloadTask?.cancel()
            reloadTask = nil
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .bottom, spacing: AppTheme.Spacing.medium) {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.tiny) {
                Text("This week in history")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(AppTheme.Colors.accent)
                    .textCase(.uppercase)
                Text("This Week in History")
                    .font(AppTheme.Font.largeTitle)
                    .foregroundStyle(.primary)
                Text("\(weekRangeText) · \(items.count) \(items.count == 1 ? "release" : "releases")")
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            layoutPicker
        }
    }

    private var layoutPicker: some View {
        HStack(spacing: 2) {
            ForEach(LayoutMode.allCases) { mode in
                Button {
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        layout = mode
                    }
                } label: {
                    Image(systemName: mode.icon)
                        .font(AppTheme.Font.heading)
                        .foregroundStyle(layout == mode ? AppTheme.Colors.accent : .secondary)
                        .frame(width: 30, height: 26)
                        .background {
                            if layout == mode {
                                Capsule().fill(AppTheme.Colors.cardFill(for: scheme))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(mode.label)
                .accessibilityLabel(mode.label)
            }
        }
        .padding(3)
        .background(Capsule().fill(AppTheme.Colors.surfaceGhost(for: scheme)))
        .overlay(Capsule().stroke(AppTheme.Colors.strokeDefault(for: scheme), lineWidth: 0.5))
    }

    // MARK: - Week strip

    private var weekStrip: some View {
        HStack(spacing: AppTheme.Spacing.tiny) {
            ForEach(buckets) { bucket in
                Button {
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        selectedDay = isSelected(bucket.date) ? nil : bucket.date
                    }
                } label: {
                    weekCell(bucket)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel(for: bucket))
                .accessibilityAddTraits(isSelected(bucket.date) ? .isSelected : [])
            }
        }
    }

    private func weekCell(_ bucket: DayBucket) -> some View {
        let fill = fillOpacity(for: bucket.count)
        let selected = isSelected(bucket.date)
        return VStack(spacing: 2) {
            Text(bucket.date.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                .font(AppTheme.Font.tiny)
                .foregroundStyle(selected ? AppTheme.Colors.accent : .secondary)
                .kerning(AppTheme.Kerning.tight)
            Text(bucket.date.formatted(.dateTime.day()))
                .font(AppTheme.Font.title3)
                .foregroundStyle(bucket.isToday ? AppTheme.Colors.accent : .primary)
            Text(bucket.count == 0 ? "—" : "\(bucket.count)")
                .font(AppTheme.Font.tiny)
                .foregroundStyle(.tertiary)
            if bucket.isToday {
                Circle()
                    .fill(AppTheme.Colors.accent)
                    .frame(width: 5, height: 5)
                    .shadow(color: AppTheme.Colors.accent.opacity(0.5), radius: 3)
            } else {
                Color.clear.frame(width: 5, height: 5)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppTheme.Spacing.small)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                    .fill(AppTheme.Colors.cardFill(for: scheme))
                RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                    .fill(AppTheme.Colors.accent.opacity(fill))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                .stroke(
                    selected ? AppTheme.Colors.accent : AppTheme.Colors.strokeDefault(for: scheme),
                    lineWidth: selected ? 2 : 0.5
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous))
    }

    // MARK: - Day sections

    private func daySection(_ bucket: DayBucket) -> some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            VStack(alignment: .leading, spacing: 2) {
                Text(dayKicker(bucket.date) + (bucket.isToday ? " · Today" : ""))
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(AppTheme.Colors.accent)
                    .textCase(.uppercase)
                Text(bucket.count == 0 ? "Nothing yet" : "\(bucket.count) \(bucket.count == 1 ? "Release" : "Releases")")
                    .font(AppTheme.Font.title2)
                    .foregroundStyle(.primary)
            }

            if bucket.count == 0 {
                Text("Nothing from your library released on this day.")
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, AppTheme.Spacing.medium)
            } else if layout == .grid {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: AppTheme.Spacing.medium)],
                    spacing: AppTheme.Spacing.large
                ) {
                    ForEach(bucket.items) { item in
                        HistoryPosterCard(
                            item: item,
                            yearsAgo: yearsAgo(item),
                            colorScheme: scheme
                        )
                    }
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(bucket.items) { item in
                        HistoryListRow(
                            item: item,
                            yearsAgo: yearsAgo(item),
                            colorScheme: scheme
                        )
                        if item.id != bucket.items.last?.id {
                            Divider().opacity(0.5)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                        .fill(AppTheme.Colors.cardFill(for: scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                        .stroke(AppTheme.Colors.strokeDefault(for: scheme), lineWidth: 0.5)
                )
            }
        }
    }

    private var emptyAllWeek: some View {
        VStack(spacing: AppTheme.Spacing.small) {
            Image(systemName: "clock.arrow.circlepath")
                .font(AppTheme.Font.largeTitle)
                .foregroundStyle(.tertiary)
            Text("Nothing this week")
                .font(AppTheme.Font.title3)
            Text("Titles you own that were released this week in previous years will appear here.")
                .font(AppTheme.Font.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppTheme.Spacing.section)
    }

    // MARK: - Data

    private var buckets: [DayBucket] {
        let dates = weekDates
        var result = dates.map { DayBucket(date: $0, items: []) }
        for item in items {
            guard let release = item.releaseDate else { continue }
            let releaseMD = calendar.dateComponents([.month, .day], from: release)
            guard let index = dates.firstIndex(where: {
                calendar.dateComponents([.month, .day], from: $0) == releaseMD
            }) else { continue }
            result[index].items.append(item)
        }
        for index in result.indices {
            result[index].items.sort {
                ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast)
            }
        }
        return result
    }

    private var visibleBuckets: [DayBucket] {
        guard let selectedDay else { return buckets }
        return buckets.filter { calendar.isDate($0.date, inSameDayAs: selectedDay) }
    }

    private var weekDates: [Date] {
        let start = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private var weekRangeText: String {
        guard let first = weekDates.first, let last = weekDates.last else { return "" }
        let start = first.formatted(.dateTime.month(.wide).day())
        let end = last.formatted(.dateTime.day())
        return "\(start) – \(end)"
    }

    private func yearsAgo(_ item: MediaThumbnailMetadata) -> Int {
        guard let release = item.releaseDate else { return 0 }
        return max(0, calendar.dateComponents([.year], from: release, to: now).year ?? 0)
    }

    private func dayKicker(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    private func isSelected(_ date: Date) -> Bool {
        guard let selectedDay else { return false }
        return calendar.isDate(selectedDay, inSameDayAs: date)
    }

    private func fillOpacity(for count: Int) -> Double {
        switch count {
        case 0: return 0
        case 1: return 0.10
        case 2: return 0.18
        case 3: return 0.27
        default: return 0.36
        }
    }

    private func accessibilityLabel(for bucket: DayBucket) -> String {
        let day = bucket.date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        return "\(day), \(bucket.count) \(bucket.count == 1 ? "release" : "releases")"
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    private func reload() async {
        if items.isEmpty { isLoading = true }
        let actor = MediaFilterActor.shared(modelContainer: modelContainer)
        let result = try? await actor.filterAndSort(
            category: .onThisWeek,
            searchText: "",
            sortOrder: .newestRelease,
            network: [],
            language: [],
            genre: [],
            year: [],
            state: [],
            badge: nil,
            provider: [],
            groupBy: .none,
            collectionID: nil,
            limit: 500,
            offset: 0,
            pageOnly: false,
            libraryVersion: MediaStateService.shared.libraryChangeToken,
            payloadVersion: MediaStateService.shared.fullRefreshToken
        )
        guard !Task.isCancelled else { return }
        items = result?.displayed ?? []
        isLoading = false
    }
}

// MARK: - Grid card

@MainActor
private struct HistoryPosterCard: View {
    let item: MediaThumbnailMetadata
    let yearsAgo: Int
    let colorScheme: ColorScheme

    @State private var isHovered = false

    private var themeColor: Color {
        item.themeColorHex.flatMap { Color(hex: $0) } ?? AppTheme.Colors.surfaceMuted(for: colorScheme)
    }

    private var ageTint: Color {
        switch yearsAgo {
        case 20...: return Color(hex: "D6A23E") ?? .orange
        case 10...: return Color(hex: "8B5CF6") ?? .purple
        case 5...: return Color(hex: "1FA79A") ?? .teal
        default: return Color(hex: "3FA35B") ?? .green
        }
    }

    var body: some View {
        NavigationLink(value: item.id) {
            ZStack(alignment: .bottom) {
                CachedImage(
                    url: item.posterURL.flatMap(URL.init(string:)),
                    targetSize: .thumbSmall,
                    themeColor: themeColor
                ) { _ in
                } placeholder: {
                    Rectangle()
                        .fill(themeColor.opacity(0.18))
                        .overlay {
                            Image(systemName: (item.type ?? .movie) == .movie ? "film" : "tv")
                                .font(AppTheme.Font.title2)
                                .foregroundStyle(themeColor.opacity(0.5))
                        }
                }
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(isHovered ? 0.62 : 0.34)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                VStack(spacing: AppTheme.Spacing.tiny) {
                    if isHovered {
                        Text(item.title)
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    Text("\(yearsAgo) \(yearsAgo == 1 ? "year" : "years")")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(ageTint))
                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
                }
                .padding(.horizontal, AppTheme.Spacing.tiny)
                .padding(.bottom, AppTheme.Spacing.tiny)
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 0.5)
            }
            .scaleEffect(isHovered ? 1.02 : 1)
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onHover { hovering in
                isHovered = hovering
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title), released \(yearsAgo) \(yearsAgo == 1 ? "year" : "years") ago")
    }
}

// MARK: - List row

@MainActor
private struct HistoryListRow: View {
    let item: MediaThumbnailMetadata
    let yearsAgo: Int
    let colorScheme: ColorScheme

    private var themeColor: Color {
        item.themeColorHex.flatMap { Color(hex: $0) } ?? AppTheme.Colors.surfaceMuted(for: colorScheme)
    }

    private var ageTint: Color {
        switch yearsAgo {
        case 20...: return Color(hex: "D6A23E") ?? .orange
        case 10...: return Color(hex: "8B5CF6") ?? .purple
        case 5...: return Color(hex: "1FA79A") ?? .teal
        default: return Color(hex: "3FA35B") ?? .green
        }
    }

    var body: some View {
        NavigationLink(value: item.id) {
            HStack(spacing: AppTheme.Spacing.medium) {
                CachedImage(
                    url: item.posterURL.flatMap(URL.init(string:)),
                    targetSize: .thumbSmall,
                    themeColor: themeColor
                ) { _ in
                } placeholder: {
                    Rectangle().fill(themeColor.opacity(0.18))
                }
                .aspectRatio(contentMode: .fill)
                .frame(width: 48, height: 70)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text([item.network, item.type?.rawValue].compactMap { $0 }.joined(separator: " · "))
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: AppTheme.Spacing.small)

                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(yearsAgo)")
                        .font(AppTheme.Font.title2)
                        .foregroundStyle(ageTint)
                    Text(yearsAgo == 1 ? "year ago" : "years ago")
                        .font(AppTheme.Font.tiny)
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                }
            }
            .padding(.horizontal, AppTheme.Spacing.medium)
            .padding(.vertical, AppTheme.Spacing.small)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
