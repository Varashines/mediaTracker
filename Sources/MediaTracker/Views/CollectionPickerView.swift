import SwiftUI
import SwiftData

struct CollectionPickerView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) var colorScheme
    @Query(filter: #Predicate<MediaCollection> { $0.smartRulesData == nil }, sort: \MediaCollection.name) private var collections: [MediaCollection]
    let item: MediaItem
    @State private var searchText = ""

    private var filteredCollections: [MediaCollection] {
        guard !searchText.isEmpty else { return collections }
        return collections.filter { $0.name.localizedStandardContains(searchText) }
    }

    var body: some View {
        VStack(spacing: AppTheme.Spacing.large) {
            Text("Add to Collection")
                .font(AppTheme.Font.title3)

            if collections.isEmpty {
                VStack(spacing: AppTheme.Spacing.medium) {
                    Image(systemName: "folder.badge.plus")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No collections found.")
                        .foregroundStyle(.secondary)
                    Text("Create one from the My Collections hub.")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, AppTheme.Spacing.pageMargin)
            } else {
                VStack(spacing: AppTheme.Spacing.small) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(AppTheme.Font.label)
                            .foregroundStyle(.tertiary)
                        TextField("Search collections", text: $searchText)
                            .textFieldStyle(.plain)
                            .font(AppTheme.Font.body)
                    }
                    .padding(.horizontal, AppTheme.Spacing.small)
                    .padding(.vertical, AppTheme.Spacing.micro)
                    .background(
                        RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .padding(.horizontal, AppTheme.Spacing.micro)

                    ScrollView {
                        VStack(spacing: AppTheme.Spacing.small) {
                            ForEach(filteredCollections) { collection in
                                CollectionToggleRow(collection: collection, item: item)
                            }
                        }
                        .padding(.horizontal, AppTheme.Spacing.micro)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }

            Button {
                dismiss()
            } label: {
                Text("Done")
                    .padding(.horizontal, AppTheme.Spacing.pageMargin)
                    .padding(.vertical, AppTheme.Spacing.small)
                    .background(AppTheme.Colors.accent)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .hoverScaled(.subtle)
        }
        .padding(AppTheme.Spacing.xLarge)
        .background(AppTheme.Colors.surface(for: colorScheme))
        // 2A: Esc clears search first; second Esc dismisses the sheet.
        .onExitCommand {
            if !searchText.isEmpty {
                searchText = ""
            } else {
                dismiss()
            }
        }
    }
}

struct CollectionToggleRow: View {
    let collection: MediaCollection
    let item: MediaItem
    @State private var isHovered = false
    
    var isInCollection: Bool {
        item.collections.contains(where: { $0.id == collection.id })
    }
    
    var body: some View {
        Button {
            toggle()
        } label: {
            HStack {
                CollectionIconView(systemImage: collection.systemImage, font: AppTheme.Font.bodyMedium, color: AppTheme.Colors.accent)
                    .frame(width: 24)
                Text(collection.name)
                    .font(AppTheme.Font.body)
                Spacer()
                Image(systemName: isInCollection ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isInCollection ? AppTheme.Colors.accent : .secondary)
            }
            .padding(AppTheme.Spacing.small)
            .background(
                RoundedRectangle(cornerRadius: AppTheme.Radius.medium, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.primary.opacity(0.03))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.01 : 1.0)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
        .onHover { hovering in
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) { isHovered = hovering }
        }
        .accessibilityLabel("\(collection.name), \(isInCollection ? "in collection" : "not in collection")")
        .accessibilityHint("Double tap to toggle")
        .accessibilityAddTraits(isInCollection ? .isSelected : [])
    }
    
    private func toggle() {
        let wasInCollection = isInCollection
        if isInCollection {
            collection.completedItemIDs.removeAll { $0 == item.id }
            item.collections.removeAll(where: { $0.id == collection.id })
        } else {
            item.collections.append(collection)
        }
        collection.touch()

        if let context = item.modelContext {
            SaveCoordinator.shared.forceSave(context)
        }
        MediaStateService.shared.postMediaStateChanged()

        // Match add-to-library feedback — the checkmark flip was silent before.
        FeedbackManager.shared.trigger(.click)
        AppErrorState.shared.showToast(
            wasInCollection ? "Removed from \(collection.name)" : "Added to \(collection.name)",
            style: wasInCollection ? .info : .success,
            duration: 2.0
        )
    }
}
