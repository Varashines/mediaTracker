import Foundation
import SwiftData

/// Cross-surface library mutations. Presentation layers decide which feedback,
/// toast, navigation, or animation to show from the returned result.
@MainActor
struct LibraryCommands {
    struct TasteChange: Sendable {
        let isRemoving: Bool
        let selectedValue: TasteValue
        let storedValue: TasteValue
    }

    @discardableResult
    static func setTaste(_ value: TasteValue, on item: MediaItem) -> TasteChange? {
        guard item.modelContext != nil else { return nil }
        let isRemoving = item.taste == value
        let storedValue: TasteValue = isRemoving ? .none : value
        let change = TasteChange(
            isRemoving: isRemoving,
            selectedValue: value,
            storedValue: storedValue
        )

        // Mutate on the click frame; cache/save/broadcast work stays deferred.
        item.tasteValue = storedValue.rawValue
        item.lastInteractionDate = Date()

        Task { @MainActor [weak item] in
            guard let item, item.modelContext != nil else { return }
            item.syncCachedProperties(dirty: [])
            if let context = item.modelContext {
                SaveCoordinator.shared.requestSave(context)
            }
            MediaStateService.shared.postMediaStateChanged(itemID: item.persistentModelID)
            MediaStateService.shared.postTasteChanged()

            if PreferenceStore.shared.bool(AppPreference.syncTMDBFavorites),
               (value == .love || isRemoving) {
                let tmdbID = Int(item.id.split(separator: "_").last ?? "") ?? Int(item.id) ?? 0
                if tmdbID > 0 {
                    let mediaType = item.type ?? .movie
                    let shouldFavorite = !isRemoving && storedValue == .love
                    Task.detached(priority: .utility) {
                        _ = try? await APIClient.shared.setTMDBFavorite(
                            mediaType: mediaType,
                            tmdbID: tmdbID,
                            favorite: shouldFavorite
                        )
                    }
                }
            }
        }
        return change
    }
}
