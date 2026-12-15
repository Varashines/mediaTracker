import SwiftUI
import SwiftData

private actor HubCountsCache {
    static let shared = HubCountsCache()
    private var counts: [NavigationCategory: Int]?
    private var customCounts: [UUID: Int]?
    private var savedAt: Date?
    private var version: Int?

    func load(version requestedVersion: Int) -> ([NavigationCategory: Int], [UUID: Int])? {
        guard let savedAt, savedAt > Date().addingTimeInterval(-300),
              let version, version == requestedVersion else {
            counts = nil; customCounts = nil; return nil
        }
        guard let counts, let customCounts else { return nil }
        return (counts, customCounts)
    }

    func save(counts: [NavigationCategory: Int], customCounts: [UUID: Int], version newVersion: Int) {
        self.counts = counts
        self.customCounts = customCounts
        self.version = newVersion
        savedAt = Date()
    }
}

struct SmartCollectionsHubView: View {
    @Binding var selection: SidebarItem?
    var refreshID: Int = 0
    
    @Environment(\.modelContext) private var modelContext

    @AppStorage("pinned_system_categories") private var pinnedSystemCategories: String = "Release Radar"
    
    @State private var counts: [NavigationCategory: Int] = [:]
    @State private var customSmartCounts: [UUID: Int] = [:]
    @State private var countsLoaded = false
    @State private var lastCountsToken: Int = -1
    @State private var countsRefreshTask: Task<Void, Never>?
    private func getFilterActor() -> MediaFilterActor {
        MediaFilterActor.shared(modelContainer: modelContext.container)
    }
    @State private var showingCreateSheet = false
    @State private var initialIsSmart = true
    @State private var customSmartCollections: [MediaCollection] = []
    @State private var manualCollections: [MediaCollection] = []
    
    private let smartCategories: [NavigationCategory] = NavigationCategory.allCases.filter(\.isSmartCategory)
    /// Standard library views. They already had predicates, matchers and empty
    /// states but no entry point, so surface them next to the smart collections.
    private let libraryCategories: [NavigationCategory] = [.inProgress, .watchlist, .completed, .disliked]
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.xLarge) {
                // 1. SYSTEM SMART COLLECTIONS
                sectionHeaderMini("Smart Collections")
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .padding(.top, AppTheme.Spacing.pageMargin)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: AppTheme.Spacing.large)], spacing: AppTheme.Spacing.large) {
                    let pinnedList = pinnedSystemCategories.split(separator: ",").map(String.init)
                    ForEach(smartCategories, id: \.self) { category in
                        SmartCollectionCard(
                            title: category.title,
                            icon: category.icon,
                            description: description(for: category),
                            count: countsLoaded ? counts[category] : nil,
                            accentColor: AppTheme.Colors.accent,
                            isPinned: pinnedList.contains(category.rawValue),
                            onPinToggle: { togglePinned(category) }
                        ) {
                            selection = .category(category)
                        }
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                sectionHeaderMini("Library Views")
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .padding(.top, AppTheme.Spacing.small)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: AppTheme.Spacing.large)], spacing: AppTheme.Spacing.large) {
                    let pinnedList = pinnedSystemCategories.split(separator: ",").map(String.init)
                    ForEach(libraryCategories, id: \.self) { category in
                        SmartCollectionCard(
                            title: category.title,
                            icon: category.icon,
                            description: description(for: category),
                            count: countsLoaded ? counts[category] : nil,
                            accentColor: AppTheme.Colors.accent,
                            isPinned: pinnedList.contains(category.rawValue),
                            onPinToggle: { togglePinned(category) }
                        ) {
                            selection = .category(category)
                        }
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                HStack {
                    sectionHeaderMini("Your Collections")
                    Spacer()
                    collectionCreationMenu
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .padding(.top, AppTheme.Spacing.small)

                // 2. CUSTOM SMART PLAYLISTS
                HStack {
                    sectionHeaderMini("Smart Playlists")
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .padding(.top, AppTheme.Spacing.small)
                
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 25)], spacing: 25) {
                    if customSmartCollections.isEmpty {
                        emptyStatePlaceholder(title: "No Smart Playlists", subtitle: "Automate your library organization.", color: AppTheme.Colors.accent) {
                            initialIsSmart = true
                            showingCreateSheet = true
                        }
                    } else {
                        ForEach(Array(customSmartCollections.enumerated()), id: \.element.id) { idx, collection in
                            SmartCollectionCard(
                                collection: collection,
                                title: collection.name,
                                icon: collection.systemImage,
                                description: collection.smartRuleSet.summary,
                                 count: countsLoaded ? customSmartCounts[collection.id] : nil,
                                accentColor: AppTheme.Colors.accent
                            ) {
                                selection = .collection(collection.id, name: collection.name, icon: collection.systemImage)
                            }
                            .modifier(StaggerModifier(index: idx))
                        }
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)

                // 3. MANUAL COLLECTIONS
                HStack {
                    sectionHeaderMini("Manual Collections")
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .padding(.top, AppTheme.Spacing.grid)
                
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 25)], spacing: 25) {
                    if manualCollections.isEmpty {
                        emptyStatePlaceholder(title: "No Manual Collections", subtitle: "Curate your own media sets.", color: AppTheme.Colors.accent) {
                            initialIsSmart = false
                            showingCreateSheet = true
                        }
                    } else {
                        ForEach(Array(manualCollections.enumerated()), id: \.element.id) { idx, collection in
                            SmartCollectionCard(
                                collection: collection,
                                title: collection.name,
                                icon: collection.systemImage,
                                description: "Hand-picked items for custom viewing.",
                                count: collection.items.count,
                                accentColor: AppTheme.Colors.accent
                            ) {
                                selection = .collection(collection.id, name: collection.name, icon: collection.systemImage)
                            }
                            .modifier(StaggerModifier(index: idx + customSmartCollections.count))
                        }
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                
                Spacer(minLength: 50)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .sheet(isPresented: $showingCreateSheet) {
            CreateCollectionSheet(initialIsSmart: initialIsSmart)
        }
        .task {
            await fetchCollections()
            let token = MediaStateService.shared.libraryChangeToken
            if let cached = await HubCountsCache.shared.load(version: token) {
                self.counts = cached.0
                self.customSmartCounts = cached.1
                self.countsLoaded = true
            } else {
                await fetchCounts()
            }
        }
        .onChange(of: refreshID) { _, _ in
            countsLoaded = false
            Task {
                await fetchCollections()
                await fetchCounts()
            }
        }
        // Leaf observer: full-refresh ticks must not re-eval this hub body.
        .background {
            MediaStateLeafObserver(
                onFullRefresh: {
                    Task { await fetchCollections() }
                    // Only recompute when the library actually moved since last counts.
                    let token = MediaStateService.shared.libraryChangeToken
                    guard token != lastCountsToken else { return }
                    countsLoaded = false
                    countsRefreshTask?.cancel()
                    countsRefreshTask = Task {
                        // Coalesce full-refresh ticks; land after the 500ms stats debounce.
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        guard !Task.isCancelled else { return }
                        let current = MediaStateService.shared.libraryChangeToken
                        guard current != lastCountsToken else { return }
                        await fetchCounts()
                    }
                }
            )
        }
        .onDisappear {
            countsRefreshTask?.cancel()
            countsRefreshTask = nil
        }
    }
    
    private func sectionHeaderMini(_ title: String) -> some View {
        Text(title.uppercased())
            .font(AppTheme.Font.caption)
            .foregroundStyle(.secondary)
            .kerning(1.2)
    }

    private var collectionCreationMenu: some View {
        Menu {
            Button {
                initialIsSmart = true
                showingCreateSheet = true
            } label: {
                Label("Smart Playlist", systemImage: "sparkles")
            }

            Button {
                initialIsSmart = false
                showingCreateSheet = true
            } label: {
                Label("Manual Collection", systemImage: "folder.badge.plus")
            }
        } label: {
            Label("New Collection", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .controlSize(.regular)
        .accessibilityLabel("Create collection")
    }

    private func emptyStatePlaceholder(title: String, subtitle: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(AppTheme.Font.subtitle)
                Text(subtitle)
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
            }
            .padding(AppTheme.Spacing.grid)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .stroke(color.opacity(0.3), style: StrokeStyle(lineWidth: 1.5, dash: [5]))
            }
            .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card))
        }
        .buttonStyle(.plain)
    }

    private func description(for category: NavigationCategory) -> String {
        switch category {
        case .releaseRadar: return "New releases, premieres, finales, and full-season drops available now."
        case .smartUpcoming: return "Upcoming premieres and newly released debuts in your library."
        case .catchUp: return "Liked shows with episodes to catch up on before the next release."
        case .loved: return "Your absolute favorites, marked with a heart."
        case .binge: return "Shows ready for your next binge, including full-season drops."
        case .quickBites: return "Movies under 90 minutes and shows with episodes 35 minutes or less."
        case .archive: return "On hold or dropped items you've shelved."
        case .inProgress: return "Movies and shows you've started but not finished."
        case .watchlist: return "Titles you've saved to watch next."
        case .completed: return "Everything you've finished."
        case .disliked: return "Titles you've actively disliked."
        case .onThisWeek: return "Titles you own that were released this week in previous years."
        default: return ""
        }
    }

    private func fetchCollections() async {
        let smart = try? modelContext.fetch(
            FetchDescriptor<MediaCollection>(
                predicate: #Predicate { $0.smartRulesData != nil },
                sortBy: [SortDescriptor(\.name)]
            )
        )
        let manual = try? modelContext.fetch(
            FetchDescriptor<MediaCollection>(
                predicate: #Predicate { $0.smartRulesData == nil },
                sortBy: [SortDescriptor(\.name)]
            )
        )
        if let smart, let manual {
            self.customSmartCollections = smart
            self.manualCollections = manual
        }
    }

    private func fetchCounts() async {
        let actor = getFilterActor()
        
        // Count smart categories directly on actor (actor serializes calls anyway)
        var smartCounts: [NavigationCategory: Int] = [:]
        for cat in smartCategories + libraryCategories {
            if Task.isCancelled { return }
            do {
                let count = try await actor.countItems(category: cat)
                smartCounts[cat] = count
            } catch {
                AppLogger.debug("Error fetching count for \(cat.rawValue): \(error)")
            }
        }
        
        // Count custom collections directly
        var customCounts: [UUID: Int] = [:]
        for collection in customSmartCollections {
            if Task.isCancelled { return }
            do {
                let count = try await actor.countItems(category: .all, collectionID: collection.id)
                customCounts[collection.id] = count
            } catch {
                AppLogger.debug("Error fetching count for smart collection \(collection.name): \(error)")
            }
        }
        
        let token = MediaStateService.shared.libraryChangeToken
        await HubCountsCache.shared.save(counts: smartCounts, customCounts: customCounts, version: token)
        await MainActor.run {
            lastCountsToken = token
            AppTheme.Animation.with(AppTheme.Animation.easeInOut) {
                self.counts = smartCounts
                self.customSmartCounts = customCounts
                self.countsLoaded = true
            }
        }
    }

    private func togglePinned(_ category: NavigationCategory) {
        var pinned = pinnedSystemCategories.split(separator: ",").map(String.init)
        if let index = pinned.firstIndex(of: category.rawValue) {
            pinned.remove(at: index)
        } else {
            pinned.append(category.rawValue)
        }
        pinnedSystemCategories = pinned.joined(separator: ",")
    }
}

private struct HoverIconButton: View {
    let systemImage: String
    let color: Color
    /// Announced by VoiceOver; the glyph alone is meaningless out of context.
    let label: String
    var hoverColor: Color? = nil
    let action: () -> Void

    @State private var isButtonHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isButtonHovered ? (hoverColor ?? color) : color)
                .frame(width: 28, height: 28)
                .background {
                    Circle()
                        .fill(.ultraThinMaterial)
                }
                .overlay {
                    Circle()
                        .stroke(Color.primary.opacity(isButtonHovered ? 0.15 : 0.08), lineWidth: 0.5)
                }
                .scaleEffect(isButtonHovered ? 1.1 : 1.0)
                .shadow(color: Color.black.opacity(isButtonHovered ? 0.08 : 0), radius: 3, y: 1.5)
                .contentShape(Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isButtonHovered = $0 }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isButtonHovered)
        .accessibilityLabel(label)
    }
}

private struct SmartCollectionCard: View {
    var collection: MediaCollection? = nil
    let title: String
    let icon: String
    let description: String
    let count: Int?
    let accentColor: Color
    var isPinned: Bool = false
    var onPinToggle: (() -> Void)? = nil
    let action: () -> Void
    
    @State private var isHovered = false
    @FocusState private var focusedControl: String?
    @State private var showingEditSheet = false
    @State private var showingDeleteConfirmation = false
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var colorScheme
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                ZStack {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                        .fill(accentColor.opacity(0.14))
                        .frame(width: 44, height: 44)
                        .overlay {
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                                .stroke(accentColor.opacity(0.2), lineWidth: 0.8)
                        }
                    
                    CollectionIconView(systemImage: icon, font: .system(size: 18, weight: .semibold), color: accentColor)
                }
                
                Spacer()
                
                ZStack(alignment: .trailing) {
                    HStack(spacing: 6) {
                        if collection != nil {
                            HoverIconButton(systemImage: "pencil", color: accentColor, label: "Edit collection") {
                                showingEditSheet = true
                                FeedbackManager.shared.trigger(.click)
                            }
                            .focused($focusedControl, equals: "edit")
                        }

                        HoverIconButton(systemImage: (collection?.isPinned ?? isPinned) ? "pin.fill" : "pin", color: accentColor, label: (collection?.isPinned ?? isPinned) ? "Unpin collection" : "Pin collection") {
                            if let collection = collection {
                                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                    collection.isPinned.toggle()
                                }
                                SaveCoordinator.shared.requestSave(modelContext)
                                MediaStateService.shared.postMediaStateChanged()
                            } else {
                                onPinToggle?()
                            }
                            FeedbackManager.shared.trigger(.click)
                        }
                        .focused($focusedControl, equals: "pin")

                        if collection != nil {
                            HoverIconButton(systemImage: "trash", color: .red, label: "Delete collection") {
                                showingDeleteConfirmation = true
                            }
                            .focused($focusedControl, equals: "delete")
                        }
                    }
                    .opacity(isHovered || focusedControl != nil ? 1 : 0)
                    .allowsHitTesting(isHovered || focusedControl != nil)

                    idleStatus
                        .opacity(isHovered || focusedControl != nil ? 0 : 1)
                        .allowsHitTesting(false)
                }
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(AppTheme.Font.heading)
                
                Text(description)
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(AppTheme.Spacing.medium)
                .background {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                        .fill(AppTheme.Colors.cardFill(for: colorScheme))
                        .overlay {
                            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                                .stroke(Color.primary.opacity(isHovered ? 0.12 : 0.05), lineWidth: 0.8)
                        }
                        // Always-present shadow with 0 radius when idle so the
                        // spring interpolates on hover instead of appearing instantly.
                        .shadow(
                            color: isHovered ? accentColor.opacity(colorScheme == .dark ? 0.12 : 0.08) : .clear,
                            radius: isHovered ? 10 : 0,
                            y: isHovered ? 5 : 0
                        )
                }
        .scaleEffect(isHovered ? 1.04 : 1.0)
        // Shadow already conditional above; keep scale+shadow animation always
        // attached so hover interpolates instead of popping.
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
        .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        .onTapGesture {
            action()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title), \(description)")
        .accessibilityValue(count.map { "\($0) items" } ?? "Loading")
        .accessibilityHint("Open collection")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .onHover { isHovered = $0 }
        .contextMenu {
            if let collection = collection {
                Button {
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) { collection.isPinned.toggle() }
                } label: {
                    Label(collection.isPinned ? "Unpin from Sidebar" : "Pin to Sidebar", systemImage: collection.isPinned ? "pin.slash.fill" : "pin")
                }
                
                Button {
                    showingEditSheet = true
                } label: {
                    Label("Edit Collection", systemImage: "pencil")
                }
                
                Divider()
                
                Button(role: .destructive) {
                    showingDeleteConfirmation = true
                } label: {
                    Label("Delete Collection", systemImage: "trash")
                }
            } else if onPinToggle != nil {
                Button {
                    onPinToggle?()
                } label: {
                    Label(isPinned ? "Unpin from Sidebar" : "Pin to Sidebar", systemImage: isPinned ? "pin.slash.fill" : "pin")
                }
            }
        }
        .sheet(isPresented: $showingEditSheet) {
            if let collection = collection {
                CreateCollectionSheet(editingCollection: collection)
            }
        }
        .alert("Delete Collection?", isPresented: $showingDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                guard let collection else { return }
                // Tombstone in the cloud *before* removing the row: a plain hard delete left
                // the remote row live, so the next sync re-created the collection. Capture
                // primitives (the @Model isn't Sendable) for the detached Task.
                let id = collection.id
                let name = collection.name
                let systemImage = collection.systemImage
                let notes = collection.notes
                let isPinned = collection.isPinned
                let isSmart = collection.isSmart
                let smartRules = collection.smartRulesData.flatMap { String(data: $0, encoding: .utf8) }
                let completedItemIDs = collection.completedItemIDs
                let container = modelContext.container
                Task {
                    await CloudSyncService(modelContainer: container).markCollectionDeleted(
                        id: id,
                        name: name,
                        systemImage: systemImage,
                        notes: notes,
                        isPinned: isPinned,
                        isSmart: isSmart,
                        smartRules: smartRules,
                        completedItemIDs: completedItemIDs
                    )
                }
                modelContext.delete(collection)
                SaveCoordinator.shared.requestSave(modelContext)
                MediaStateService.shared.postMediaStateChanged()
                FeedbackManager.shared.trigger(.click)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(title) and its organization will be removed. Media in your library will not be deleted.")
        }
    }

    @ViewBuilder
    private var idleStatus: some View {
        if let count {
            if count > 0 {
                Text("\(count)")
                    .font(AppTheme.Font.caption2.weight(.bold))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, AppTheme.Spacing.tiny)
                    .padding(.vertical, 3.5)
                    .background(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10))
                    .clipShape(Capsule())
                    .overlay {
                        Capsule().stroke(accentColor.opacity(0.25), lineWidth: 0.8)
                    }
            } else {
                Text("0")
                    .font(AppTheme.Font.bodyMedium)
                    .foregroundStyle(.secondary.opacity(0.4))
            }
        } else {
            RoundedRectangle(cornerRadius: AppTheme.Radius.small)
                .fill(accentColor.opacity(0.08))
                .frame(width: 32, height: 18)
                .skeletonPulse()
        }
    }
}
