import SwiftUI
import SwiftData

struct BulkItem: Identifiable {
    let id: String
    let title: String
    let posterURL: String?
    let typeValue: String?
    let searchPayload: SearchPayload
}

struct BulkCollectionManagerView: View {
    let collection: MediaCollection
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    
    @State private var searchText = ""
    @State private var selectedItemIDs: Set<String> = []
    @State private var allItems: [BulkItem] = []
    @State private var isLoading = true
    
    var collectionMemberIDs: Set<String> {
        Set(collection.items.map { $0.id })
    }
    
    var filteredItems: [BulkItem] {
        if searchText.isEmpty {
            return allItems
        } else {
            let tokens = SearchScorer.tokenize(searchText)
            let scorer = SearchScorer(tokens: tokens)
            let members = collectionMemberIDs
            
            // AND pass first, mirroring MediaFilterActor.refineResults semantics
            var scored = allItems.compactMap { item -> (BulkItem, Int)? in
                guard !members.contains(item.id) else { return nil }
                let evaluation = scorer.evaluate(payload: item.searchPayload)
                guard evaluation.isEligibleForAllTokens else { return nil }
                return (item, evaluation.score)
            }
            
            // Fall back to OR if AND produced nothing and query has multiple tokens
            if scored.isEmpty, tokens.count > 1 {
                scored = allItems.compactMap { item -> (BulkItem, Int)? in
                    guard !members.contains(item.id) else { return nil }
                    let evaluation = scorer.evaluate(payload: item.searchPayload)
                    guard evaluation.isEligibleForAnyToken else { return nil }
                    return (item, evaluation.score)
                }
            }
            
            scored.sort { $0.1 > $1.1 }
            return scored.map(\.0)
        }
    }
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Manage Items")
                        .font(AppTheme.Font.title3)
                    Text("Add or remove items from '\(collection.name)'")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppTheme.Spacing.large)
                .padding(.vertical, AppTheme.Spacing.medium)
                
                HStack {
                    Image(systemName: "magnifyingglass")
                        .font(AppTheme.Font.body)
                        .foregroundStyle(.secondary)
                    TextField("Search your library...", text: $searchText)
                        .font(AppTheme.Font.body)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, AppTheme.Spacing.small)
                .padding(.vertical, AppTheme.Spacing.tiny)
                .background(Color.primary.opacity(0.05))
                .cornerRadius(AppTheme.Radius.small)
                .padding(.horizontal, AppTheme.Spacing.medium)
                .padding(.bottom, AppTheme.Spacing.small)
                
                if isLoading {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 160))], spacing: 16) {
                            ForEach(0..<12, id: \.self) { _ in
                                VStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                        .fill(Color.primary.opacity(0.06))
                                        .aspectRatio(2/3, contentMode: .fill)
                                    RoundedRectangle(cornerRadius: AppTheme.Radius.micro)
                                        .fill(Color.primary.opacity(0.04))
                                        .frame(height: 10)
                                }
                            }
                        }
                        .padding(.horizontal, AppTheme.Spacing.large)
                        .padding(.vertical, AppTheme.Spacing.small)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 160))], spacing: 16) {
                            ForEach(filteredItems) { item in
                                BulkItemCard(item: item, isSelected: selectedItemIDs.contains(item.id)) {
                                    toggleSelection(for: item)
                                }
                            }
                        }
                        .padding(.horizontal, AppTheme.Spacing.large)
                        .padding(.vertical, AppTheme.Spacing.small)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // No .cancelAction — onExitCommand owns Esc (two-step clear → close).
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Changes") {
                        saveChanges()
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
            .onAppear {
                selectedItemIDs = Set(collection.items.map { $0.id })
            }
            // 2A: Esc clears search first; second Esc closes the sheet.
            .onExitCommand {
                if !searchText.isEmpty {
                    searchText = ""
                } else {
                    dismiss()
                }
            }
            .task {
                let container = modelContext.container
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\.title)])
                descriptor.propertiesToFetch = MediaItem.thumbnailPropertiesWithCast + [\.overview]
                let items = (try? context.fetch(descriptor)) ?? []
                let bulkItems = items.map { item in
                    BulkItem(
                        id: item.id,
                        title: item.title,
                        posterURL: item.posterURL,
                        typeValue: item.typeValue,
                        searchPayload: item.searchPayload
                    )
                }
                await MainActor.run {
                    allItems = bulkItems
                    isLoading = false
                }
            }
        }
        .frame(minWidth: 600, minHeight: 450, maxHeight: 650)
    }
    
    private func toggleSelection(for item: BulkItem) {
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }
    
    private func saveChanges() {
        // Clean up completedItemIDs for removed items
        let removedIDs = collection.items.filter { !selectedItemIDs.contains($0.id) }.map { $0.id }
        for id in removedIDs {
            collection.completedItemIDs.removeAll { $0 == id }
        }

        collection.items.removeAll { item in
            !selectedItemIDs.contains(item.id)
        }

        let idsToAdd = selectedItemIDs.filter { id in
            !collection.items.contains(where: { $0.id == id })
        }

        if !idsToAdd.isEmpty {
            let descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { idsToAdd.contains($0.id) })
            if let itemsToAdd = try? modelContext.fetch(descriptor) {
                collection.items.append(contentsOf: itemsToAdd)
            }
        }

        collection.touch()

        // Summary feedback — Save previously closed silently.
        let addedCount = idsToAdd.count
        let removedCount = removedIDs.count
        if addedCount > 0 || removedCount > 0 {
            var summary: [String] = []
            if addedCount > 0 { summary.append("+\(addedCount)") }
            if removedCount > 0 { summary.append("−\(removedCount)") }
            AppErrorState.shared.showToast(
                "\(collection.name) updated (\(summary.joined(separator: ", ")))",
                style: .success
            )
        }
        
        SaveCoordinator.shared.forceSave(modelContext)
        MediaStateService.shared.postMediaStateChanged()
    }
}

struct BulkItemCard: View {
    let item: BulkItem
    let isSelected: Bool
    let onToggle: () -> Void
    
    var body: some View {
        Button {
            onToggle()
        } label: {
            VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                // Poster
                if let posterURL = item.posterURL, let url = URL(string: "https://image.tmdb.org/t/p/w300\(posterURL)") {
                    CachedImage(url: url, targetSize: .thumbSmall) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.1))
                            .frame(width: 120, height: 180)
                    }
                    .frame(width: 120, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large))
                } else {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.large)
                        .fill(Color.primary.opacity(0.1))
                        .frame(width: 120, height: 180)
                        .overlay {
                            Image(systemName: item.typeValue == "Movie" ? "film" : "tv")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                }
                
                // Selection Indicator
                Circle()
                    .fill(isSelected ? AppTheme.Colors.accent : Color.black.opacity(0.3))
                    .frame(width: 24, height: 24)
                    .overlay {
                        Image(systemName: isSelected ? "checkmark" : "plus")
                            .font(AppTheme.Font.label)
                            .foregroundStyle(.white)
                    }
                    .padding(AppTheme.Spacing.tiny)
            }
            
            Text(item.title)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("Toggle \(item.title)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .padding(AppTheme.Spacing.micro)
        .background(isSelected ? AppTheme.Colors.accent.opacity(0.1) : Color.clear)
        .cornerRadius(16)
    }
}

#Preview("Bulk Collection Manager") {
    BulkCollectionManagerView(collection: {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: MediaItem.self, MediaCollection.self, configurations: config)
        let context = container.mainContext
        let collection = MediaCollection(name: "Favorites", systemImage: "heart.fill")
        context.insert(collection)
        return collection
    }())
    .modelContainer(try! ModelContainer(
        for: MediaItem.self, MediaCollection.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    ))
}
