import SwiftData
import SwiftUI

@MainActor
struct SidebarNavigation: View {
    @Binding var selection: SidebarItem?
    @Query(filter: #Predicate<MediaCollection> { $0.isPinned }) private var pinnedCollections:
        [MediaCollection]
    @AppStorage("pinned_system_categories") private var pinnedSystemCategories: String = "Release Radar"
    @State private var renameTarget: MediaCollection?
    @State private var renameText: String = ""
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        // Native source-list selection (List(selection:) + .tag) so macOS draws the standard
        // sidebar highlight, adapts it to the accent colour, inactive windows, Increase Contrast
        // and keyboard navigation. The previous hand-drawn pill used white text on the user's
        // accent, which failed contrast on five of six palettes.
        List(selection: $selection) {
            sidebarRow(
                title: NavigationCategory.home.title, icon: NavigationCategory.home.icon,
                item: .category(.home))
            sidebarRow(
                title: NavigationCategory.discover.title,
                icon: NavigationCategory.discover.icon, item: .category(.discover))
            sidebarRow(
                title: NavigationCategory.upcoming.title,
                icon: NavigationCategory.upcoming.icon, item: .category(.upcoming))
            sidebarRow(
                title: NavigationCategory.onThisWeek.title,
                icon: NavigationCategory.onThisWeek.icon, item: .category(.onThisWeek))

            Section("Library") {
                sidebarRow(
                    title: NavigationCategory.all.title, icon: NavigationCategory.all.icon,
                    item: .category(.all))
                sidebarRow(
                    title: NavigationCategory.movie.title, icon: NavigationCategory.movie.icon,
                    item: .category(.movie))
                sidebarRow(
                    title: NavigationCategory.tvShow.title, icon: NavigationCategory.tvShow.icon,
                    item: .category(.tvShow))
            }

            Section("Collections") {
                sidebarRow(
                    title: NavigationCategory.smartHub.title,
                    icon: NavigationCategory.smartHub.icon, item: .category(.smartHub))

                let pinnedSystemList = pinnedSystemCategories.split(separator: ",")
                    .map(String.init)
                    .compactMap { NavigationCategory(rawValue: $0) }
                    .filter { $0 != .onThisWeek }

                ForEach(pinnedSystemList) { category in
                    sidebarRow(
                        title: category.title,
                        icon: category.icon,
                        item: .category(category)) {
                        Button("Unpin from Sidebar") {
                            unpinSystemCategory(category)
                        }
                    }
                }

                ForEach(pinnedCollections) { collection in
                    sidebarRow(
                        title: collection.name, icon: collection.systemImage,
                        item: .collection(
                            collection.id, name: collection.name, icon: collection.systemImage)) {
                        Button("Open") {
                            selection = .collection(
                                collection.id, name: collection.name, icon: collection.systemImage)
                        }
                        Button("Rename…") {
                            renameText = collection.name
                            renameTarget = collection
                        }
                        Button("Unpin from Sidebar") {
                            collection.isPinned = false
                            collection.touch()
                            if collection.modelContext != nil {
                                SaveCoordinator.shared.requestSave(modelContext)
                            }
                        }
                    }
                }
            }

            Section("Analytics") {
                sidebarRow(
                    title: NavigationCategory.insights.title,
                    icon: NavigationCategory.insights.icon, item: .category(.insights))
                sidebarRow(
                    title: "Year in Review",
                    icon: "calendar", item: .yearReview)
            }
        }
        .listStyle(.sidebar)
        .alert("Rename Collection", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let target = renameTarget, target.modelContext != nil {
                    target.name = trimmed
                    target.touch()
                    SaveCoordinator.shared.requestSave(modelContext)
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
    }

    private func unpinSystemCategory(_ category: NavigationCategory) {
        var pins = pinnedSystemCategories.split(separator: ",")
            .map(String.init)
            .filter { $0 != category.rawValue }
        if pins.isEmpty { pins = [] }
        pinnedSystemCategories = pins.joined(separator: ",")
    }

    private func sidebarRow(title: String, icon: String, item: SidebarItem, @ViewBuilder contextMenuItems: () -> some View = { EmptyView() }) -> some View {
        let isSelected = selection == item

        let iconName: String
        if isSelected && !icon.isEmoji {
            if icon.contains(".fill") || icon == "calendar" || icon == "cpu" || icon == "sparkles" || icon == "calendar.badge.clock" || icon == "calendar.badge.sparkles" || icon == "sparkles.tv" || icon == "sparkles.rectangle.stack" {
                iconName = icon
            } else {
                iconName = "\(icon).fill"
            }
        } else {
            iconName = icon
        }

        return HStack(spacing: AppTheme.Spacing.tiny) {
            if iconName.isEmoji {
                Text(iconName)
            } else {
                Image(systemName: iconName)
                    .frame(width: AppTheme.Spacing.large)
                    .contentTransition(.symbolEffect(.replace))
            }
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .tag(item)
        .contextMenu(menuItems: contextMenuItems)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
