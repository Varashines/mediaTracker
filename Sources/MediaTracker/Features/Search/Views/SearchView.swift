import SwiftData
import SwiftUI

struct SearchView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var colorScheme

    @Binding var searchText: String
    @Binding var isSearchActive: Bool
    var viewModel: MediaViewModel
    let onClose: () -> Void

    @State private var searchVM: SearchViewModel
    @AppStorage("recent_searches") private var recentSearchesData: String = ""

    private var selectedType: SearchType {
        get { viewModel.filter.searchTypeFilter }
        nonmutating set { viewModel.filter.searchTypeFilter = newValue }
    }

    private var isOnlineOnly: Bool {
        viewModel.filter.searchSourceFilter == .online
    }

    private var hasQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The source toggle has nothing to filter on the Cast & Crew tab: its
    /// filmography grid intentionally merges owned and unowned titles, marking
    /// the owned ones with a library badge.
    private var showsSourceFilter: Bool {
        hasQuery && selectedType != .castCrew
    }

    /// Visible content for the loading skeleton — library hits do not count
    /// while the "Online only" filter is hiding them.
    private var hasVisibleLocalResults: Bool {
        !isOnlineOnly && !searchVM.filteredLocalResults.isEmpty
    }

    private var hasVisibleWebResults: Bool {
        !searchVM.allWebResults.isEmpty
    }

    private func setOnlineOnly(_ enabled: Bool) {
        let target: SearchSourceFilter = enabled ? .online : .all
        guard viewModel.filter.searchSourceFilter != target else { return }
        if AppThemeCoordinator.isReducingVisualEffects {
            viewModel.filter.searchSourceFilter = target
        } else {
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                viewModel.filter.searchSourceFilter = target
            }
        }
    }

    private var recentSearches: [String] {
        recentSearchesData.split(separator: "\n").map(String.init)
    }

    private func addRecentSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return }
        var recent = recentSearches
        recent.removeAll { $0.lowercased() == trimmed.lowercased() }
        recent.insert(trimmed, at: 0)
        recentSearchesData = Array(recent.prefix(5)).joined(separator: "\n")
    }

    private var popularSearches: [String] {
        var titles: [String] = []
        for movie in viewModel.trendingMovies.prefix(4) {
            titles.append(movie.title)
        }
        for show in viewModel.trendingShows.prefix(4) {
            titles.append(show.title)
        }
        var unique: [String] = []
        for t in titles {
            let trimmed = t.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !unique.contains(where: { $0.lowercased() == trimmed.lowercased() }) {
                unique.append(trimmed)
            }
        }
        if unique.isEmpty {
            return ["Breaking Bad", "Oppenheimer", "Succession", "Severance", "Chernobyl", "Dune"]
        }
        return Array(unique.prefix(6))
    }

    init(
        searchText: Binding<String>, isSearchActive: Binding<Bool>,
        initialType: MediaType? = nil, viewModel: MediaViewModel,         onSelectLocal: ((MediaItem) -> Void)? = nil,
        modelContainer: ModelContainer,
        onClose: @escaping () -> Void = {}

    ) {
        self._searchText = searchText
        self._isSearchActive = isSearchActive
        self.viewModel = viewModel
        self.onSelectLocal = onSelectLocal
        self.onClose = onClose
        self._searchVM = State(initialValue: SearchViewModel(modelContainer: modelContainer))

        if let type = initialType {
            let searchType: SearchType
            switch type {
            case .movie: searchType = .movie
            case .tvShow: searchType = .tvShow
            }
            viewModel.filter.searchTypeFilter = searchType
        }
    }

    var onSelectLocal: ((MediaItem) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            offlineWarningSection
            if selectedType == .castCrew && !searchText.isEmpty && !searchVM.personMatches.isEmpty {
                castCrewTwoPaneLayout
            } else {
                resultsScrollView
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search movies and shows")
        .searchSuggestions {
            if searchText.isEmpty {
                ForEach(recentSearches.prefix(10), id: \.self) { query in
                    Text(query)
                        .searchCompletion(query)
                }
            }
        }
        .onChange(of: searchText) { _, newValue in
            searchVM.syncDisplayCache(viewModel.display)
            searchVM.handleSearchTextChange(newValue, selectedType: selectedType)
        }
        .onChange(of: selectedType) { _, newType in
            searchVM.syncDisplayCache(viewModel.display)
            searchVM.clearWebResults()
            if !searchText.isEmpty {
                searchVM.triggerSearch(text: searchText, selectedType: newType)
            }
        }
        // Leaf observer: refreshedItemID reads must not re-eval this whole body.
        .background {
            MediaStateLeafObserver(
                onRefreshedItem: { _ in
                    searchVM.syncDisplayCache(viewModel.display)
                    // Batch metadata-refresh storms — one re-search per quiet second.
                    searchVM.scheduleRefreshedItemRetrigger(text: searchText, selectedType: selectedType)
                }
            )
        }
        .onSubmit(of: .search) { addRecentSearch(searchText) }
        .alert("Search Error", isPresented: $searchVM.showError, presenting: searchVM.errorMessage) { _ in
            Button("OK") { searchVM.errorMessage = nil }
        } message: { message in
            Text(message)
        }
        .onAppear {
            searchVM.syncDisplayCache(viewModel.display)
            viewModel.fetchTrendingIfNeeded()
            if !searchText.isEmpty && searchVM.filteredLocalResults.isEmpty && searchVM.allWebResults.isEmpty {
                searchVM.triggerSearch(text: searchText, selectedType: selectedType)
            }
        }
        .onDisappear {
            searchVM.cancelSearchTaskOnly()
        }
        .background {
            if isSearchActive {
                Group {
                    Button("") { viewModel.filter.searchTypeFilter = .all }
                        .keyboardShortcut("1", modifiers: [.command, .option])
                    Button("") { viewModel.filter.searchTypeFilter = .movie }
                        .keyboardShortcut("2", modifiers: [.command, .option])
                    Button("") { viewModel.filter.searchTypeFilter = .tvShow }
                        .keyboardShortcut("3", modifiers: [.command, .option])
                    Button("") { viewModel.filter.searchTypeFilter = .castCrew }
                        .keyboardShortcut("4", modifiers: [.command, .option])
                    if showsSourceFilter {
                        Button("") { setOnlineOnly(!isOnlineOnly) }
                            .keyboardShortcut("o", modifiers: [.command, .option])
                    }
                }
                .opacity(0)
                // Shortcut vehicles only — hide from VoiceOver and the hit-test path.
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var filterBar: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()

                SegmentedPillControl(
                    options: SearchType.allCases,
                    selection: Binding(
                        get: { selectedType },
                        set: { viewModel.filter.searchTypeFilter = $0 }
                    )
                ) { type, isSelected in
                    HStack(spacing: AppTheme.Spacing.micro) {
                        if let icon = searchTypeIcon(type) {
                            Image(systemName: icon)
                                .font(.system(size: 11, weight: .semibold))
                        }

                        Text(searchTypeTitle(type))
                            .font(isSelected ? AppTheme.Font.bodyBold : AppTheme.Font.body)
                    }
                }

                if showsSourceFilter {
                    onlineOnlyToggle
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                Spacer()

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .help("Close search")
                .accessibilityLabel("Close search")
            }
            .padding(.horizontal, AppTheme.Spacing.pageMargin)
            .padding(.vertical, AppTheme.Spacing.small)

            Divider().padding(.horizontal, AppTheme.Spacing.pageMargin)
        }
        .animation(AppTheme.Animation.fade, value: showsSourceFilter)
    }

    /// Sliding capsule switch for the source filter.
    ///
    /// A native switch sits at a different height and in a different visual
    /// language than the capsule pills; this one keeps their proportions and
    /// animates its knob, so the state change reads as part of the same row.
    /// Grey = library and online together, green = online only. The wifi glyph
    /// lives on the knob, so the control still says what it controls without a
    /// text label.
    @ViewBuilder
    private var onlineOnlyToggle: some View {
        let hiddenCount = searchVM.filteredLocalResults.count

        Toggle(
            isOn: Binding(
                get: { isOnlineOnly },
                set: { setOnlineOnly($0) }
            )
        ) {
            EmptyView()
        }
        .toggleStyle(CapsuleSwitchToggleStyle())
        .help(isOnlineOnly
              ? "Online results only — click to include your library"
              : "Library and online results — click for online only")
        .accessibilityLabel("Online results only")
        .accessibilityValue(isOnlineOnly
                            ? "On, \(hiddenCount) library matches hidden"
                            : "Off")
    }

    private func searchTypeTitle(_ type: SearchType) -> String {
        switch type {
        case .all: return "All"
        case .movie: return "Movies"
        case .tvShow: return "TV Shows"
        case .castCrew: return "Cast & Crew"
        }
    }

    private func searchTypeIcon(_ type: SearchType) -> String? {
        switch type {
        case .all: return nil
        case .movie: return "film.fill"
        case .tvShow: return "tv.fill"
        case .castCrew: return "person.2.fill"
        }
    }

    @ViewBuilder
    private var offlineWarningSection: some View {
        if searchVM.isOfflineResultsOnly {
            HStack {
                Image(systemName: "wifi.slash")
                Text("Offline: showing library results only")
            }
            .font(AppTheme.Font.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, AppTheme.Spacing.tiny)
            .frame(maxWidth: .infinity)
            .background(Color.red.opacity(0.1))
        }
    }

    @ViewBuilder
    private var resultsScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.pageMargin) {
                if searchText.isEmpty {
                    recentSearchesLandingSection
                } else if searchVM.isSearching && !hasVisibleLocalResults && !hasVisibleWebResults {
                    // Container-level shimmer — one animation for all five rows.
                    VStack(spacing: AppTheme.Spacing.medium) {
                        ForEach(0..<5, id: \.self) { _ in
                            HStack(spacing: AppTheme.Spacing.medium) {
                                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                    .fill(Color.secondary.opacity(0.08))
                                    .frame(width: 50, height: 75)
                                VStack(alignment: .leading, spacing: 6) {
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.micro)
                                        .fill(Color.secondary.opacity(0.08))
                                        .frame(height: 14)
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.micro)
                                        .fill(Color.secondary.opacity(0.06))
                                        .frame(width: 120, height: 10)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        }
                    }
                    .padding(.vertical, AppTheme.Spacing.small)
                    .shimmering()
                } else {
                    if !isOnlineOnly {
                        localResultsSection
                    }
                    webResultsSection
                }
            }
                .padding(.vertical, AppTheme.Spacing.xLarge)
                // Identity only on type change; the full-tree .id(selectedType)
                // forced a complete recreate of every result cell on each
                // filter tab switch.
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: selectedType)
                .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: isOnlineOnly)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .trackFastScrollingEnv()
    }

    // MARK: – Cast & Crew layout

    private var showingCastCrewResults: Bool {
        !searchVM.castCrewResults.isEmpty
    }

    private var castCrewTwoPaneLayout: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
                personPillsRow
                castCrewGridSection
            }
            .padding(.vertical, AppTheme.Spacing.xLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
    }

    /// Centered horizontal row of person cast cards.
    private var personPillsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: AppTheme.Spacing.medium) {
                ForEach(searchVM.personMatches, id: \.id) { person in
                    personCastCard(person)
                }
            }
            .padding(.horizontal, AppTheme.Spacing.pageMargin)
            .padding(.vertical, AppTheme.Spacing.small)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func personCastCard(_ person: TMDBPersonSearchEntry) -> some View {
        let isSelected = searchVM.selectedPerson?.id == person.id
        let member = SimpleCastMember(
            id: String(person.id ?? 0),
            name: person.name ?? "Unknown",
            characterName: person.known_for_department ?? "",
            profileURL: APIClient.tmdbImageURL(path: person.profile_path, size: "w185"),
            order: 0
        )
        return CastMemberCard(member: member, themeColor: AppTheme.Colors.accent) {
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                searchVM.selectPerson(person)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                .stroke(isSelected ? AppTheme.Colors.accent : Color.clear, lineWidth: 2)
        )
        .shadow(color: isSelected ? AppTheme.Colors.accent.opacity(0.25) : .clear, radius: 6, y: 2)
        .accessibilityLabel(person.name ?? "person")
    }

    @ViewBuilder
    private var castCrewGridSection: some View {        if showingCastCrewResults {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack.fill")
                        .foregroundStyle(.secondary)
                    Text("Filmography")
                        .font(AppTheme.Font.title3)
                    Text("\(searchVM.castCrewResults.count)")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                let visible = searchVM.castCrewShowingAll
                    ? searchVM.castCrewResults
                    : Array(searchVM.castCrewResults.prefix(SearchViewModel.castCrewCap))
                let columns = [GridItem(.adaptive(minimum: 160), spacing: 20, alignment: .top)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(Array(visible.enumerated()), id: \.element.result.id) { idx, entry in
                        CastCrewCell(
                            entry: entry,
                            staggerIndex: idx,
                            onAddRecent: { addRecentSearch(searchText) },
                            onAdd: { searchVM.addMedia(entry.result, modelContext: modelContext) { item in
                                onSelectLocal?(item)
                            } }
                        )
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                if searchVM.castCrewResults.count > SearchViewModel.castCrewCap {
                    Button {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            searchVM.castCrewShowingAll.toggle()
                        }
                    } label: {
                        Text(searchVM.castCrewShowingAll ? "Show less" : "Show all (\(searchVM.castCrewResults.count))")
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(AppTheme.Colors.accent)
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 32)
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .contentShape(Rectangle())
                }
            }
            Divider().padding(.horizontal, AppTheme.Spacing.pageMargin)
        } else if !searchVM.isSearching {
            VStack(spacing: AppTheme.Spacing.small) {
                Image(systemName: "person.2.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary.opacity(0.5))
                Text("Select a person to see their filmography")
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, AppTheme.Spacing.xLarge)
        }
    }

    private func removeRecentSearch(_ query: String) {
        var recent = recentSearches
        recent.removeAll { $0 == query }
        recentSearchesData = recent.joined(separator: "\n")
    }

    @ViewBuilder
    private var recentSearchesLandingSection: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
            if !recentSearches.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label("Recent Searches", systemImage: "clock.arrow.circlepath")
                            .font(AppTheme.Font.heading)
                            .foregroundStyle(.secondary)
                        
                        Spacer()
                        
                        Button {
                            recentSearchesData = ""
                        } label: {
                            Text("Clear History")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.red.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    
                    FlowLayout(spacing: 8) {
                        ForEach(recentSearches, id: \.self) { query in
                            HStack(spacing: 6) {
                                Button {
                                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                        searchText = query
                                        addRecentSearch(query)
                                    }
                                } label: {
                                    Text(query)
                                        .font(AppTheme.Font.body)
                                        .foregroundStyle(.primary)
                                        .frame(minHeight: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                        removeRecentSearch(query)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 32, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(query) from recent searches")
                            }
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                            .background(Color.primary.opacity(0.06))
                            .cornerRadius(AppTheme.Radius.medium)
                        }
                    }
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                }
            }

            VStack(alignment: .leading, spacing: 16) {
                Label(recentSearches.isEmpty ? "Popular Searches" : "Suggested Searches", systemImage: "sparkles")
                    .font(AppTheme.Font.heading)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)

                FlowLayout(spacing: 8) {
                    ForEach(popularSearches, id: \.self) { query in
                        Button {
                            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                searchText = query
                                addRecentSearch(query)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 10))
                                    .foregroundStyle(AppTheme.Colors.accent)
                                Text(query)
                                    .font(AppTheme.Font.body)
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                            .background(AppTheme.Colors.cardFill(for: colorScheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                    .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 0.5)
                            )
                            .cornerRadius(AppTheme.Radius.medium)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
            }
        }
    }

    @ViewBuilder
    private var localResultsSection: some View {
        if !searchText.isEmpty && !searchVM.filteredLocalResults.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    Image(systemName: "tray.full.fill")
                        .foregroundStyle(.secondary)
                    Text("In Your Library")
                        .font(AppTheme.Font.title3)
                    
                    Text("\(searchVM.filteredLocalResults.count)")
                        .font(AppTheme.Font.caption2)
                        .contentTransition(.numericText())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                let columns = [GridItem(.adaptive(minimum: 160), spacing: 20, alignment: .top)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(Array(searchVM.filteredLocalResults.enumerated()), id: \.element.id) { idx, metadata in
                        MediaThumbnailView(metadata: metadata, mode: .grid, showTypeBadge: selectedType == .all) {
                            addRecentSearch(searchText)
                            if let item = modelContext.model(for: metadata.id) as? MediaItem {
                                onSelectLocal?(item)
                            }
                        }
                        .equatable()
                        .accessibilityAddTraits(.isButton)
                        .modifier(StaggerModifier(index: idx, modulo: 6, delayPerStep: 0.04, verticalOffset: 6))
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
            }
            
            Divider().padding(.horizontal, AppTheme.Spacing.pageMargin)
        }
    }

    @ViewBuilder
    private var webResultsSection: some View {
        let combined = searchVM.allWebResults
        if !combined.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .foregroundStyle(.secondary)
                    Text("Global Search")
                        .font(AppTheme.Font.title3)
                    
                    Text("\(combined.count)")
                        .font(AppTheme.Font.caption2)
                        .contentTransition(.numericText())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, AppTheme.Spacing.tiny)
                        .padding(.vertical, AppTheme.Spacing.micro)
                        .background(.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                let columns = [GridItem(.adaptive(minimum: 160), spacing: 20, alignment: .top)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(Array(combined.enumerated()), id: \.element.id) { idx, result in
                        MediaThumbnailView(result: result, isLocal: false) {
                            addRecentSearch(searchText)
                            searchVM.addMedia(result, modelContext: modelContext) { item in
                                onSelectLocal?(item)
                            }
                        }
                        .equatable()
                        .accessibilityAddTraits(.isButton)
                        .modifier(StaggerModifier(index: idx, modulo: 6, delayPerStep: 0.04, verticalOffset: 6))
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
            }
        } else if !searchVM.isSearching && !searchText.isEmpty {
            if selectedType == .castCrew && searchVM.personMatches.count > 1 && searchVM.selectedPerson == nil {
                // Picker is showing but no person chosen yet — prompt instead of "no results".
                VStack(spacing: AppTheme.Spacing.small) {
                    Image(systemName: "person.2.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary.opacity(0.5))
                    Text("Select a person above to see their filmography")
                        .font(AppTheme.Font.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, AppTheme.Spacing.large)
            } else if selectedType != .castCrew, isOnlineOnly,
                      searchVM.isOfflineResultsOnly || !searchVM.filteredLocalResults.isEmpty {
                onlineOnlyEmptyState
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        }
    }

    /// Shown when "Online only" is on and the global section is empty. Separates
    /// "TMDB has no match" from "you are offline", and never leaves the held-back
    /// library matches unreachable.
    @ViewBuilder
    private var onlineOnlyEmptyState: some View {
        let localCount = searchVM.filteredLocalResults.count
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: AppTheme.Spacing.small) {
            Image(systemName: searchVM.isOfflineResultsOnly ? "wifi.slash" : "globe")
                .font(.title2)
                .foregroundStyle(.secondary.opacity(0.5))

            Text(searchVM.isOfflineResultsOnly
                 ? "Online results unavailable"
                 : "No online results for “\(trimmed)”")
                .font(AppTheme.Font.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if localCount > 0 {
                Text(localCount == 1
                     ? "1 title in your library matches."
                     : "\(localCount) titles in your library match.")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.tertiary)

                Button {
                    setOnlineOnly(false)
                } label: {
                    Text("Show library matches")
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(AppTheme.Colors.accent)
                        .padding(.horizontal, AppTheme.Spacing.small)
                        .padding(.vertical, AppTheme.Spacing.tiny)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Turn off the Online only filter")
            } else if searchVM.isOfflineResultsOnly {
                Text("Reconnect to search TMDB.")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, AppTheme.Spacing.large)
        .padding(.horizontal, AppTheme.Spacing.pageMargin)
    }
}

#Preview("Search View") {
    @Previewable @State var searchText = ""
    @Previewable @State var isSearchActive = true
    @Previewable @State var viewModel = MediaViewModel()
    let container = try! ModelContainer(
        for: MediaItem.self, TVShowDetails.self, TVSeason.self, TVEpisode.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    
    SearchView(
        searchText: $searchText,
        isSearchActive: $isSearchActive,
        viewModel: viewModel,
        modelContainer: container
    )
}

/// A filmography grid cell for Cast & Crew results. Owned titles show a small
/// library-icon pill (top-left) that fades out on hover.
private struct CastCrewCell: View {
    let entry: (result: MediaSearchResult, isLocal: Bool)
    let staggerIndex: Int
    let onAddRecent: () -> Void
    let onAdd: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            MediaThumbnailView(result: entry.result, isLocal: entry.isLocal) {
                onAddRecent()
                if !entry.isLocal {
                    onAdd()
                }
            }
            .equatable()
            .accessibilityAddTraits(.isButton)
            .modifier(StaggerModifier(index: staggerIndex, modulo: 6, delayPerStep: 0.04, verticalOffset: 6))

            if entry.isLocal {
                Image(systemName: "tray.full.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Capsule().fill(.green.opacity(0.85)))
                    .padding(AppTheme.Spacing.tiny)
                    .opacity(isHovered ? 0 : 1)
                    .animation(AppTheme.Animation.fade, value: isHovered)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
    }
}


/// Capsule switch used by the search source filter.
///
/// Keeps the pill row's proportions while behaving like a switch: the thumb
/// travels the full track, the track tints grey (both sources) or green
/// (online only), and the wifi glyph rides with the thumb. No text label.
private struct CapsuleSwitchToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme

    private let trackWidth: CGFloat = 54
    private let trackHeight: CGFloat = 30
    private let knobDiameter: CGFloat = 24
    private let inset: CGFloat = 3

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(configuration.isOn
                          ? Color.semanticGreen(for: colorScheme)
                          : Color.secondary.opacity(0.28))

                Circle()
                    .fill(Color.white)
                    .overlay {
                        Image(systemName: "wifi")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(configuration.isOn
                                             ? Color.semanticGreen(for: colorScheme)
                                             : Color.secondary)
                    }
                    .frame(width: knobDiameter, height: knobDiameter)
                    .padding(inset)
                    .offset(x: configuration.isOn ? trackWidth - knobDiameter - inset * 2 : 0)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
            }
            .frame(width: trackWidth, height: trackHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(
            AppThemeCoordinator.isReducingVisualEffects ? nil : AppTheme.Animation.springSnappy,
            value: configuration.isOn
        )
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}
