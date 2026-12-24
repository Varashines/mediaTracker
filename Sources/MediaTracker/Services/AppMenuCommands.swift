import SwiftUI

/// Menu-bar actions owned by the library window.
///
/// Views advertise the actions they can perform through focused scene values so the menu bar is
/// the single place every command (and its keyboard shortcut) is discoverable, searchable from
/// Help, and correctly enabled. Without a handler — for example while another app is frontmost —
/// the menu items are disabled rather than silently swallowing shortcuts.
struct LibraryMenuHandler {
    var openCategory: (NavigationCategory) -> Void
    var openSearch: () -> Void
    var goBack: () -> Void
    var refresh: () -> Void
}

/// Menu-bar actions owned by an open detail screen.
struct DetailMenuHandler {
    var refreshMetadata: () -> Void
    var shareCard: () -> Void
    var addToCollection: () -> Void
    var deleteFromLibrary: () -> Void
}

private struct LibraryMenuHandlerKey: FocusedValueKey {
    typealias Value = LibraryMenuHandler
}

private struct DetailMenuHandlerKey: FocusedValueKey {
    typealias Value = DetailMenuHandler
}

extension FocusedValues {
    var libraryMenu: LibraryMenuHandler? {
        get { self[LibraryMenuHandlerKey.self] }
        set { self[LibraryMenuHandlerKey.self] = newValue }
    }

    var detailMenu: DetailMenuHandler? {
        get { self[DetailMenuHandlerKey.self] }
        set { self[DetailMenuHandlerKey.self] = newValue }
    }
}

/// App-specific menu bar commands.
///
/// Standard macOS shortcuts stay with their standard meanings: ⌘S is never rebound (Share lives
/// here with no reserved chord), ⌘Q remains the app menu's Quit, and ⌘F opens the window's search
/// field. Commands that only make sense while a title is open are disabled until the detail screen
/// publishes its handler.
struct MediaTrackerCommands: Commands {
    @FocusedValue(\.libraryMenu) private var libraryMenu
    @FocusedValue(\.detailMenu) private var detailMenu

    var body: some Commands {
        CommandMenu("Library") {
            Button("Search…") { libraryMenu?.openSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(libraryMenu == nil)

            Divider()

            Button("Home") { libraryMenu?.openCategory(.home) }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(libraryMenu == nil)
            Button("Discover") { libraryMenu?.openCategory(.discover) }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(libraryMenu == nil)
            Button("Release Calendar") { libraryMenu?.openCategory(.upcoming) }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(libraryMenu == nil)
            Divider()
            Button("Library") { libraryMenu?.openCategory(.all) }
                .keyboardShortcut("4", modifiers: .command)
                .disabled(libraryMenu == nil)
            Button("Movies") { libraryMenu?.openCategory(.movie) }
                .keyboardShortcut("5", modifiers: .command)
                .disabled(libraryMenu == nil)
            Button("TV Shows") { libraryMenu?.openCategory(.tvShow) }
                .keyboardShortcut("6", modifiers: .command)
                .disabled(libraryMenu == nil)
            Button("Smart Hub") { libraryMenu?.openCategory(.smartHub) }
                .keyboardShortcut("7", modifiers: .command)
                .disabled(libraryMenu == nil)

            Divider()

            Button("Back") { libraryMenu?.goBack() }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(libraryMenu == nil)

            Button("Refresh") {
                if let detailMenu {
                    detailMenu.refreshMetadata()
                } else {
                    libraryMenu?.refresh()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(libraryMenu == nil && detailMenu == nil)

            Divider()

            Button("Share Card…") { detailMenu?.shareCard() }
                .disabled(detailMenu == nil)

            Button("Add to Collection…") { detailMenu?.addToCollection() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(detailMenu == nil)

            Button("Delete from Library") { detailMenu?.deleteFromLibrary() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(detailMenu == nil)
        }
    }
}
