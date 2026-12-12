import SwiftUI
import SwiftData

struct CreateCollectionSheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    
    var editingCollection: MediaCollection? = nil
    var initialIsSmart: Bool = false
    
    @State private var name = ""
    @State private var icon = "star.fill"
    @State private var iconSearchText = ""
    @State private var isSmart = false
    @State private var smartRules: [SmartRule] = []
    @State private var matchAny = false
    @State private var metadata: MediaFilterActor.LibraryMetadata?
    @State private var previewCount: Int?
    @State private var previewTask: Task<Void, Never>?
    @State private var expandedRuleIndex: Int?
    @FocusState private var isNameFocused: Bool
    @FocusState private var isIconSearchFocused: Bool
    
    let suggestedIcons = [
        // Media & Apps
        "star.fill", "heart.fill", "flame.fill", "bolt.fill", "sparkles", 
        "film", "tv", "popcorn.fill", "gamecontroller.fill", "music.note", "play.fill",
        "camera.fill", "video.fill", "theatermasks.fill", "paintbrush.fill",
        
        // Animals
        "pawprint.fill", "dog.fill", "cat.fill", "bird.fill", "ant.fill", "ladybug.fill",
        "fish.fill", "hare.fill", "tortoise.fill", "butterfly.fill", "lizard.fill",
        "monkey.fill", "bear.fill", "teddybear.fill", "owl.fill", "frog.fill",
        
        // Nature & Space
        "leaf.fill", "tree.fill", "mountain.2.fill", "sun.max.fill", "moon.stars.fill",
        "cloud.fill", "drop.fill", "rainbow", "globe.americas.fill", "tent.fill",
        "snowflake", "wind", "comet.fill",
        
        // Objects & Hobbies
        "gift.fill", "crown.fill", "trophy.fill", "medal.fill", "pills.fill",
        "briefcase.fill", "graduationcap.fill", "book.fill", "lightbulb.fill",
        "cart.fill", "bag.fill", "creditcard.fill", "hammer.fill", "wrench.and.screwdriver.fill",
        "umbrella.fill", "mug.fill", "cup.and.saucer.fill", "wineglass.fill", "fork.knife",
        "paintbrush.pointed.fill", "dice.fill", "puzzlepiece.fill",
        
        // Travel & Transport
        "airplane", "car.fill", "bicycle", "sailboat.fill", "map.fill", "tram.fill",
        "fuelpump.fill", "bed.double.fill",
        
        // Time & Organization
        "calendar", "alarm.fill", "stopwatch.fill", "timer", "hourglass", "archivebox.fill", "folder.fill",
        "paperplane.fill", "doc.text.fill", "keyboard", "mouse.fill"
    ]
    
    var filteredIcons: [String] {
        if iconSearchText.isEmpty {
            return suggestedIcons
        } else {
            return suggestedIcons.filter { $0.lowercased().contains(iconSearchText.lowercased()) }
        }
    }
    
    var body: some View {
        VStack(spacing: AppTheme.Spacing.large) {
            Text(editingCollection == nil ? "New Collection" : "Edit Collection")
                .font(AppTheme.Font.title2)
            
            ScrollView {
                VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
                    // Name Input
                    VStack(alignment: .leading, spacing: 8) {
                        Text("NAME")
                            .font(AppTheme.Font.caption2)
                            .foregroundStyle(.secondary)
                            .kerning(1.2)
                        TextField("Collection Name", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.large)
                            .font(AppTheme.Font.body)
                            .focused($isNameFocused)
                            .onSubmit(saveCollection)
                    }
                
                    // Smart Playlist Toggle
                    if editingCollection == nil ? initialIsSmart : isSmart {
                    Toggle(isOn: $isSmart.animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy))) {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle().fill(AppTheme.Colors.accent.opacity(0.12))
                                    .frame(width: 32, height: 32)
                                Image(systemName: "sparkles")
                                    .foregroundStyle(AppTheme.Colors.accent)
                                    .font(AppTheme.Font.heading)
                            }
                            
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Smart Playlist")
                                    .font(AppTheme.Font.heading)
                                Text("Dynamic rules to group media.")
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .padding()
                    .background(Color.primary.opacity(0.03))
                    .cornerRadius(AppTheme.Radius.medium)
                    .disabled(editingCollection != nil)
                    }
                
                    if isSmart {
                        smartRulesSection
                    }
                
                    // Icon Picker
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                             TextField("Search symbols...", text: $iconSearchText)
                                 .textFieldStyle(.roundedBorder)
                                 .controlSize(.regular)
                                 .font(AppTheme.Font.caption)
                                 .frame(minWidth: 160, idealWidth: 220, maxWidth: .infinity)
                                 .focused($isIconSearchFocused)


                            Spacer()
                        }
                    
                        IconPickerGridView(selectedIcon: $icon, filteredIcons: filteredIcons)
                    }
                }
            }
            .scrollIndicators(.hidden)

            // Buttons
            HStack(spacing: 16) {
                 Button("Cancel") { dismiss() }
                     .buttonStyle(.bordered)
                     .controlSize(.large)
                     .keyboardShortcut(.cancelAction)

                 Button(editingCollection == nil ? "Create" : "Save") {
                     saveCollection()
                 }
                 .buttonStyle(.borderedProminent)
                 .controlSize(.large)
                 .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                 .keyboardShortcut(.defaultAction)

            }
            .padding(.top, AppTheme.Spacing.compact)
        }
        .padding(AppTheme.Spacing.xLarge)
        .frame(minWidth: 420, idealWidth: 520, maxWidth: 640, minHeight: 560, idealHeight: 680)
        // 2A: Esc clears focused icon search first; second Esc dismisses sheet.
        .onExitCommand {
            if isIconSearchFocused && !iconSearchText.isEmpty {
                iconSearchText = ""
            } else {
                dismiss()
            }
        }
        .onAppear {
            if let editing = editingCollection {
                name = editing.name
                icon = editing.systemImage
                isSmart = editing.isSmart
                smartRules = editing.smartRules
                matchAny = editing.smartMatchAny
            } else {
                isSmart = initialIsSmart
            }
            isNameFocused = true
        }
        .task {
            // Library-sourced values for the add/edit menus (genres, networks,
            // languages actually present in the user's library).
            let actor = MediaFilterActor.shared(modelContainer: modelContext.container)
            metadata = try? await actor.fetchLibraryMetadata()
        }
        .onChange(of: smartRules) { _, _ in scheduleCountPreview() }
        .onChange(of: matchAny) { _, _ in scheduleCountPreview() }
        .onDisappear { previewTask?.cancel() }
    }

    private func saveCollection() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        if let editing = editingCollection {
            editing.name = trimmedName
            editing.systemImage = icon
            if isSmart {
                editing.smartRuleSet = SmartRuleSet(matchAny: matchAny, rules: smartRules)
            } else {
                editing.smartRulesData = nil
            }
            editing.touch()
        } else {
            let newCollection = MediaCollection(name: trimmedName, systemImage: icon, isSmart: isSmart)
            if isSmart { newCollection.smartRuleSet = SmartRuleSet(matchAny: matchAny, rules: smartRules) }
            modelContext.insert(newCollection)
        }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MediaStateService.shared.postMediaStateChanged()
        }
    }

    /// Live "Matches N titles" — debounced, same evaluation path as saved collections.
    private func scheduleCountPreview() {
        previewTask?.cancel()
        guard isSmart, !smartRules.isEmpty else {
            previewCount = nil
            return
        }
        let ruleSet = SmartRuleSet(matchAny: matchAny, rules: smartRules)
        previewCount = nil
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let actor = MediaFilterActor.shared(modelContainer: modelContext.container)
            let count = (try? await actor.countPreview(matching: ruleSet)) ?? -1
            guard !Task.isCancelled else { return }
            previewCount = count
        }
    }
    
    @ViewBuilder
    private var smartRulesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("RULES")
                    .font(AppTheme.Font.caption2)
                    .foregroundStyle(.secondary)
                    .kerning(1.2)
                Spacer()
                RuleAddMenu(smartRules: $smartRules, metadata: metadata)
            }

            if !smartRules.isEmpty {
                Picker("Match", selection: $matchAny) {
                    Text("Match All").tag(false)
                    Text("Match Any").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
            }

            if smartRules.isEmpty {
                Text("Includes everything in your library.")
                    .font(AppTheme.Font.label)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.primary.opacity(0.02))
                    .cornerRadius(10)
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(smartRules.enumerated()), id: \.offset) { idx, rule in
                        VStack(spacing: 0) {
                            HStack {
                                Label(rule.summaryLabel, systemImage: rule.symbolName)
                                    .font(AppTheme.Font.label)
                                Spacer()
                                Button {
                                    AppTheme.Animation.with(AppTheme.Animation.springGentle) {
                                        expandedRuleIndex = expandedRuleIndex == idx ? nil : idx
                                    }
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(AppTheme.Font.caption)
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(expandedRuleIndex == idx ? 180 : 0))
                                }
                                .buttonStyle(.plain)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                                .padding(.vertical, -AppTheme.Spacing.medium)
                                .accessibilityLabel(expandedRuleIndex == idx ? "Collapse \(rule.summaryLabel) rule" : "Expand \(rule.summaryLabel) rule")
                                .help("Edit rule")
                                Button {
                                    smartRules.remove(at: idx)
                                    if expandedRuleIndex == idx { expandedRuleIndex = nil }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                                .padding(.vertical, -AppTheme.Spacing.medium)
                                .accessibilityLabel("Remove \(rule.summaryLabel)")
                                .help("Remove rule")
                            }
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                            .background(Color.primary.opacity(0.05))
                            .cornerRadius(10)

                            if expandedRuleIndex == idx {
                                RuleEditorRow(rule: binding(for: idx), metadata: metadata)
                                    .padding(.horizontal, AppTheme.Spacing.small)
                                    .padding(.vertical, AppTheme.Spacing.compact)
                                    .background(Color.primary.opacity(0.03))
                                    .cornerRadius(10)
                                    .padding(.top, AppTheme.Spacing.mini)
                                    .transition(
                                        AppThemeCoordinator.isReducingVisualEffects
                                            ? .opacity
                                            : .opacity.combined(with: .move(edge: .top))
                                    )
                            }
                        }
                    }

                    // Live match count — same evaluation as saved collections
                    HStack(spacing: 6) {
                        Image(systemName: "number.circle")
                            .foregroundStyle(.secondary)
                        if let count = previewCount {
                            Text(count >= 0 ? "Matches \(count) title\(count == 1 ? "" : "s")" : "Couldn't count matches")
                                .font(AppTheme.Font.label)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Counting matches…")
                                .font(AppTheme.Font.label)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, AppTheme.Spacing.mini)
                    .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springGentle), value: previewCount)
                }
            }
        }
        .padding()
        .background(Color.primary.opacity(0.02))
        .cornerRadius(AppTheme.Radius.medium)
    }

    private func binding(for index: Int) -> Binding<SmartRule> {
        Binding(
            get: { smartRules[index] },
            set: { smartRules[index] = $0 }
        )
    }
    
}

/// Inline editor for one rule — value menus populated from the user's library
/// where applicable; fixed options for enums; free-form year entry.
struct RuleEditorRow: View {
    @Binding var rule: SmartRule
    var metadata: MediaFilterActor.LibraryMetadata?

    var body: some View {
        switch rule {
        case .genre(let current):
            multiValueMenu(
                title: "Genre",
                selected: current,
                options: (metadata?.genres.map(\.name) ?? []).filter { !$0.isEmpty }
            ) { rule = .genre($0) }

        case .network(let current):
            multiValueMenu(
                title: "Network",
                selected: current,
                options: metadata?.networks.map(\.name) ?? []
            ) { rule = .network($0) }

        case .language(let current):
            languageMenu(current: current)

        case .badge(let current):
            multiValueMenu(
                title: "Badge",
                selected: current,
                options: ["NEW", "PREMIERE", "FINALE", "RETURNING", "BINGE", "BINGE DROP", "BEHIND"]
            ) { rule = .badge($0) }

        case .releaseYear(let year, let comp):
            yearEditor(start: Binding(
                get: { String(year) },
                set: { text in if let value = Int(text.trimmingCharacters(in: .whitespaces)) { rule = .releaseYear(value, comp) } }
            ), comparison: Binding(
                get: { comp },
                set: { rule = .releaseYear(year, $0) }
            ))

        case .releaseYearRange(let start, let end):
            VStack(alignment: .leading, spacing: 8) {
                Text("FROM / TO YEAR")
                    .font(AppTheme.Font.caption2)
                    .foregroundStyle(.secondary)
                    .kerning(1.0)
                HStack(spacing: 12) {
                    yearField(String(start)) { if let v = Int($0) { rule = .releaseYearRange(v, max(v, end)) } }
                    Text("–").foregroundStyle(.secondary)
                    yearField(String(end)) { if let v = Int($0) { rule = .releaseYearRange(min(start, v), v) } }
                }
            }

        case .mediaType(let current):
            multiValueMenu(
                title: "Type",
                selected: current.map(\.rawValue),
                options: MediaType.allCases.map(\.rawValue)
            ) { selectedRaw in
                let types = selectedRaw.compactMap(MediaType.init(rawValue:))
                rule = .mediaType(types.isEmpty ? current : types)
            }

        case .state(let current):
            multiValueMenu(
                title: "Status",
                selected: current.map(\.displayName),
                options: MediaState.allCases.map(\.displayName)
            ) { selectedNames in
                let states = selectedNames.compactMap { name in MediaState.allCases.first(where: { $0.displayName == name }) }
                rule = .state(states.isEmpty ? current : states)
            }

        case .taste(let current):
            multiValueMenu(
                title: "Taste",
                selected: current.map(\.rawValue),
                options: TasteValue.allCases.map(\.rawValue)
            ) { selectedRaw in
                let tastes = selectedRaw.compactMap(TasteValue.init(rawValue:))
                rule = .taste(tastes.isEmpty ? current : tastes)
            }
        }
    }

    @ViewBuilder
    private func multiValueMenu(title: String, selected: [String], options: [String], onSelectionChange: @escaping ([String]) -> Void) -> some View {
        HStack {
            Text(title.uppercased())
                .font(AppTheme.Font.caption2)
                .foregroundStyle(.secondary)
                .kerning(1.0)
            Spacer()
            Menu {
                ForEach(options, id: \.self) { option in
                    Button {
                        var updated = selected
                        if updated.contains(option) {
                            if updated.count > 1 {
                                updated.removeAll { $0 == option }
                            }
                        } else {
                            updated.append(option)
                        }
                        onSelectionChange(updated)
                    } label: {
                        HStack {
                            Text(option)
                            if selected.contains(option) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityAddTraits(selected.contains(option) ? .isSelected : [])
                }
            } label: {
                let labelText: String = {
                    if selected.isEmpty { return "Choose…" }
                    if selected.count == 1 { return selected[0] }
                    return "\(selected[0]) +\(selected.count - 1)"
                }()
                Label(labelText, systemImage: "chevron.up.chevron.down")
            }

        }
    }

    @ViewBuilder
    private func languageMenu(current: [String]) -> some View {
        let nodes = metadata?.languages ?? []
        let options = nodes.map { LanguageUtils.languageName(for: $0.code ?? $0.name) }
        let selectedNames = current.map { LanguageUtils.languageName(for: $0) }
        multiValueMenu(
            title: "Language",
            selected: selectedNames,
            options: options
        ) { chosenNames in
            let newCodes = chosenNames.compactMap { name in
                nodes.first(where: { LanguageUtils.languageName(for: $0.code ?? $0.name) == name }).map { $0.code ?? $0.name }
            }
            rule = .language(newCodes.isEmpty ? current : newCodes)
        }
    }

    @ViewBuilder
    private func yearEditor(start: Binding<String>, comparison: Binding<SmartRule.Comparison>) -> some View {
        HStack(spacing: 12) {
            yearField(start.wrappedValue) { start.wrappedValue = $0 }
            Menu {
                Button("is") { comparison.wrappedValue = .equals }
                Button("after") { comparison.wrappedValue = .after }
                Button("before") { comparison.wrappedValue = .before }
            } label: {
                Label(comparison.wrappedValue.rawValue, systemImage: "chevron.up.chevron.down")
            }

        }
    }

    private func yearField(_ text: String, commit: @escaping (String) -> Void) -> some View {
        TextField("Year", text: Binding(
            get: { text },
            set: { commit($0) }
        ))
        .textFieldStyle(.roundedBorder)
        .frame(width: 80)
        .font(AppTheme.Font.label)
    }
}

struct IconPickerGridView: View {
    @Binding var selectedIcon: String
    let filteredIcons: [String]
    
    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                ForEach(filteredIcons, id: \.self) { iconName in
                    Button {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) { selectedIcon = iconName }
                    } label: {
                        Image(systemName: iconName)
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .background(selectedIcon == iconName ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.primary.opacity(0.05)))
                            .foregroundStyle(selectedIcon == iconName ? .white : .primary)
                            .cornerRadius(AppTheme.Radius.small)
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .accessibilityLabel(iconName)
                    .accessibilityAddTraits(selectedIcon == iconName ? .isSelected : [])
                }
            }
            .padding(.vertical, AppTheme.Spacing.micro)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 180)
    }
}

struct RuleAddMenu: View {
    @Binding var smartRules: [SmartRule]
    var metadata: MediaFilterActor.LibraryMetadata?

    // Fallbacks when library metadata hasn't loaded (or is empty) —
    // menus prefer the user's actual library values when available.
    private static let fallbackGenres = ["Action", "Adventure", "Animation", "Comedy", "Crime", "Documentary", "Drama", "Family", "Fantasy", "History", "Horror", "Music", "Mystery", "Romance", "Science Fiction", "Thriller", "War", "Western"]
    private static let fallbackNetworks = ["Netflix", "Apple TV+", "Disney+", "HBO", "Amazon", "Hulu", "Paramount", "Peacock", "BBC", "CBS", "NBC", "ABC", "FOX"]
    private static let fallbackLanguages: [(name: String, code: String)] = [("English", "en"), ("Hindi", "hi"), ("Spanish", "es"), ("French", "fr"), ("Japanese", "ja"), ("Korean", "ko"), ("German", "de"), ("Italian", "it"), ("Portuguese", "pt"), ("Chinese", "zh")]

    private var genres: [String] {
        let libraryGenres = (metadata?.genres ?? []).map(\.name).filter { !$0.isEmpty }
        return libraryGenres.isEmpty ? Self.fallbackGenres : libraryGenres
    }
    private var networks: [String] {
        let libraryNetworks = (metadata?.networks ?? []).map(\.name).filter { !$0.isEmpty }
        return libraryNetworks.isEmpty ? Self.fallbackNetworks : libraryNetworks
    }
    private var languages: [(name: String, code: String)] {
        let libraryLanguages = (metadata?.languages ?? []).compactMap { node -> (name: String, code: String)? in
            guard let code = node.code else { return nil }
            return (LanguageUtils.languageName(for: code), code)
        }
        return libraryLanguages.isEmpty ? Self.fallbackLanguages : libraryLanguages
    }

    var body: some View {
        Menu {
            Menu("Media Type") {
                Button("Only Movies") { smartRules.append(.mediaType(.movie)) }
                Button("Only TV Shows") { smartRules.append(.mediaType(.tvShow)) }
            }
            Menu("Status") {
                ForEach(MediaState.allCases, id: \.self) { state in
                    Button(state.displayName) { smartRules.append(.state(state)) }
                }
            }
            Menu("Taste") {
                Button("Loved") { smartRules.append(.taste(.love)) }
                Button("Liked") { smartRules.append(.taste(.like)) }
            }
            Menu("Release Year") {
                Button("Exactly 2024") { smartRules.append(.releaseYear(2024, .equals)) }
                Button("After 2020") { smartRules.append(.releaseYear(2020, .after)) }
                Button("Before 2000") { smartRules.append(.releaseYear(2000, .before)) }
                Button("90s (1990-1999)") { smartRules.append(.releaseYearRange(1990, 1999)) }
                Button("80s (1980-1989)") { smartRules.append(.releaseYearRange(1980, 1989)) }
            }
            Menu("Genre") {
                ForEach(genres, id: \.self) { genre in
                    Button(genre) { smartRules.append(.genre(genre)) }
                }
            }
            Menu("Badges") {
                Button("Premiere") { smartRules.append(.badge("PREMIERE")) }
                Button("Binge") { smartRules.append(.badge("BINGE")) }
                Button("Binge Drop") { smartRules.append(.badge("BINGE DROP")) }
                Button("New") { smartRules.append(.badge("NEW")) }
                Button("Finale") { smartRules.append(.badge("FINALE")) }
                Button("Returning") { smartRules.append(.badge("RETURNING")) }
            }
            Menu("Network") {
                ForEach(networks, id: \.self) { network in
                    Button(network) { smartRules.append(.network(network)) }
                }
            }
            Menu("Language") {
                ForEach(languages, id: \.code) { language in
                    Button(language.name) { smartRules.append(.language(language.code)) }
                }
            }
        } label: {
            Label("Add Rule", systemImage: "plus.circle")
                .font(AppTheme.Font.caption)
        }
    }
}
