import SwiftUI
import SwiftData

struct MainMediaGrid: View {
    let items: [MediaThumbnailMetadata]
    let isCategoryPage: Bool
    let namespace: Namespace.ID
    let disableHover: Bool
    let selectedCollectionID: UUID?
    let onLoadMore: () -> Void
    let onLoadPrevious: () -> Void
    let droppedItemCount: Int
    let isLoadingPrevious: Bool
    let columns: [GridItem]
    let isLoadingMore: Bool

    @State private var completedIDs: Set<String> = []

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: AppTheme.Spacing.grid) {
                if isLoadingPrevious {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, AppTheme.Spacing.medium)
                }

                ForEach(Array(items.enumerated()), id: \.element.id) { idx, metadata in
                    NavigationLink(value: metadata.id) {
                        gridCell(for: metadata, at: idx)
                    }
                    .buttonStyle(.interactive)
                }
                
                if isLoadingMore {
                 ProgressView()
                     .frame(maxWidth: .infinity)
                     .padding(.vertical, AppTheme.Spacing.large)
                     .transition(.opacity)
                     .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: isLoadingMore)
            }
        }
        .padding(AppTheme.Spacing.pageMargin)
        .loadCompletedCollectionIDs(for: selectedCollectionID, into: $completedIDs)
    }

    @ViewBuilder
    private func gridCell(for metadata: MediaThumbnailMetadata, at idx: Int) -> some View {
        MediaThumbnailView(
            metadata: metadata,
            mode: .grid,
            showTypeBadge: !isCategoryPage,
            namespace: namespace,
            staggerIndex: idx,
            disableHover: disableHover,
            isCompletedInCollection: completedIDs.contains(metadata.itemID),
            selectedCollectionID: selectedCollectionID
        )
        .equatable()
        .onAppear {
            if idx == 0, droppedItemCount > 0 {
                onLoadPrevious()
            }
            if metadata.id == items.last?.id {
                onLoadMore()
            }
        }
    }

    @Environment(\.modelContext) private var modelContext
}
