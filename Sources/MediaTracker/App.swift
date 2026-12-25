import SwiftUI
import SwiftData
import Combine
#if os(macOS)
import AppKit
#endif

@main
struct MediaTrackerApp: App {
    private let notificationManager = NotificationManager.shared
    @AppStorage(AppPreference.themePreference.rawValue) private var themePreference: Int = 0

    let storeFailureMessage: String?
    var sharedModelContainer: ModelContainer

    init() {
        PreferenceStore.shared.registerDefaults()
        if let container = try? StoreFactory.makeModelContainer() {
            sharedModelContainer = container
            storeFailureMessage = nil
        } else {
            // Re-run once to capture the descriptive StoreStartupError.
            do {
                sharedModelContainer = try StoreFactory.makeModelContainer()
                storeFailureMessage = nil
            } catch {
                sharedModelContainer = StoreFactory.makeRecoveryContainer()
                storeFailureMessage = error.localizedDescription
            }
        }
        // Credentials used to live in UserDefaults. Move them into the Keychain once, and delete
        // the plaintext copies. No-op on every launch after that.
        Secrets.migrateFromDefaultsIfNeeded()
        // SaveCoordinator is the sole save path — disable SwiftData's implicit
        // main-context autosave so it can't double-persist or race our debounced saves.
        sharedModelContainer.mainContext.autosaveEnabled = false
        StoreLocation.migrateLegacyAutoBackupsIfNeeded()
        NotificationManager.shared.setModelContainer(sharedModelContainer)
        DataService.shared.setModelContainer(sharedModelContainer)
        NetworkThemeManager.shared.setup(with: sharedModelContainer)

        let cacheSizeMemory = 32 * 1024 * 1024
        let cacheSizeDisk = 256 * 1024 * 1024
        let cache = URLCache(memoryCapacity: cacheSizeMemory, diskCapacity: cacheSizeDisk, directory: nil)
        URLCache.shared = cache
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var errorState = AppErrorState.shared
    @State private var lockService = AppLockService.shared
    @State private var systemColorScheme: ColorScheme = .light
    @State private var appearanceObserver: AnyCancellable?
    @State private var hasStartedDeferredServices = false

    var body: some Scene {
        WindowGroup {
            appMainContent
        }
        .modelContainer(sharedModelContainer)
        .windowResizability(.contentSize)
        .defaultWindowPlacement { content, context in
            let displayBounds = context.defaultDisplay.visibleRect
            let size = content.sizeThatFits(.unspecified)
            return WindowPlacement(
                CGPoint(
                    x: displayBounds.midX - (size.width / 2),
                    y: displayBounds.midY - (size.height / 2)
                ),
                size: size
            )
        }

        Settings {
            settingsContent
        }
        .defaultSize(
            width: AppTheme.Layout.settingsIdealWidth,
            height: AppTheme.Layout.settingsIdealHeight
        )


    }

    @ViewBuilder
    private var appMainContent: some View {
        ZStack {
            if let storeFailureMessage {
                StoreRecoveryView(message: storeFailureMessage)
            } else {
                ContentView()
                    .environment(\.appConfiguration, AppConfiguration.current)
                    .environment(\.sleepManager, SleepManager.shared)
                    .sleepModeSupport()
                    .blur(radius: lockService.isLocked ? 6 : 0)
                    // Blurring hides the library but leaves every keyboard shortcut live
                    // (⌘F, ⌘1…7, space, w), so a locked app could still be driven. This is
                    // what actually stops interaction.
                    .disabled(lockService.isLocked)
                    .allowsHitTesting(!lockService.isLocked)

                if lockService.isLocked {
                    LockScreenView()
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
        }
        .preferredColorScheme(mappedScheme)
        .tint(AppTheme.Colors.accent)
        .sensoryFeedback(HapticTrigger.shared.feedback, trigger: HapticTrigger.shared.token)
        .appErrorToast(state: errorState)
        .onAppear {
            guard storeFailureMessage == nil else { return }
            updateSystemColorScheme()
            observeSystemAppearance()
            applyTheme(themePreference)
            lockService.lock()
            startDeferredServices()
        }
        .onChange(of: themePreference) { _, newPref in applyTheme(newPref) }
        .onChange(of: scenePhase) { _, newValue in
            if newValue == .background || newValue == .inactive {
                if newValue == .background {
                    ImageCache.shared.clearMemoryCache()
                    // Persist anything still inside SaveCoordinator's debounce window.
                    // Autosave is off, so backgrounding is the last chance before the
                    // process can be suspended or killed.
                    SaveCoordinator.shared.flushAll()
                }
                lockService.lock()
            } else if newValue == .active {
                Task {
                    await BackgroundTaskManager.shared.refreshStaleBadges()
                    await BackgroundTaskManager.shared.refreshStalePremiereBadges()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            // ⌘Q: the debounce window would otherwise swallow whatever the user did in
            // the last 350 ms. willTerminate is synchronous, so the save completes before
            // the process exits.
            SaveCoordinator.shared.flushAll()
        }
        .onContinueUserActivity("com.vara.MediaTracker.viewItem") { activity in
            guard let id = activity.userInfo?["id"] as? String else { return }
            NavigationRouter.shared.pendingSpotlightItemID = id
        }
    }

    @ViewBuilder
    private var settingsContent: some View {
        // Settings is a separate window, so the lock overlay in `appMainContent` never
        // covered it. ⌘, on a locked app opened a window that could switch the lock off
        // without authentication, edit the API keys, and display the Supabase sync key in
        // cleartext with a copy button. Gate the scene itself; LockScreenView can unlock
        // from here.
        if lockService.isLocked {
            LockScreenView()
                .environment(\.appConfiguration, AppConfiguration.current)
                .modelContainer(sharedModelContainer)
                .preferredColorScheme(mappedScheme)
        } else {
            SettingsView()
                .environment(\.appConfiguration, AppConfiguration.current)
                .modelContainer(sharedModelContainer)
                .preferredColorScheme(mappedScheme)
                .tint(AppTheme.Colors.accent)
                .onAppear {
                    updateSystemColorScheme()
                    applyTheme(themePreference)
                }
                .onChange(of: themePreference) { _, newPref in applyTheme(newPref) }
        }
    }

    private var mappedScheme: ColorScheme? {
        switch themePreference {
        case 1: return .light
        case 2: return .dark
        default: return systemColorScheme
        }
    }

    private func startDeferredServices() {
        guard !hasStartedDeferredServices else { return }
        hasStartedDeferredServices = true

        Task { @MainActor in
            // Let the initial scene render and decode image textures before kicking off migrations,
            // backups, notification scheduling, and platform permission prompts.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }

            BackgroundTaskManager.shared.start(container: sharedModelContainer)
            Task.detached(priority: .utility) {
                let facetIndex = FacetIndexActor.shared(modelContainer: sharedModelContainer)
                do {
                    _ = try await facetIndex.rebuildIfNeeded()
                } catch {
                    AppLogger.error("Facet index rebuild failed: \(error)", logger: AppLogger.data)
                }

                let searchTextBackfill = SearchTextBackfillActor.shared(modelContainer: sharedModelContainer)
                do {
                    _ = try await searchTextBackfill.rebuildIfNeeded()
                } catch {
                    AppLogger.error("Search text backfill failed: \(error)", logger: AppLogger.data)
                }
            }
            await NotificationManager.shared.rescheduleWeeklyDigestIfNeeded()
            await NotificationManager.shared.scheduleAllUpcomingNotifications()
        }
    }

    private func updateSystemColorScheme() {
        #if os(macOS)
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let newScheme: ColorScheme = isDark ? .dark : .light
        if systemColorScheme != newScheme {
            systemColorScheme = newScheme
            AppThemeCoordinator.shared.appearanceDidChange()
        }
        #endif
    }

    private func observeSystemAppearance() {
        #if os(macOS)
        appearanceObserver = NSApp.publisher(for: \.effectiveAppearance)
            .receive(on: RunLoop.main)
            .sink { _ in
                updateSystemColorScheme()
            }
        #endif
    }

    private func applyTheme(_ preference: Int) {
        #if os(macOS)
        let appearance = {
            switch preference {
            case 1: return NSAppearance(named: .aqua)
            case 2: return NSAppearance(named: .darkAqua)
            default: return nil
            }
        }()
        NSApp.appearance = appearance
        for window in NSApp.windows {
            window.appearance = appearance
        }
        #endif
    }
}

/// Shown instead of the library when the SwiftData store cannot be opened/recovered.
private struct StoreRecoveryView: View {
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(AppTheme.Font.largeTitle)
                .foregroundStyle(.orange)
            Text("MediaTracker couldn't open your library")
                .font(.title2.weight(.semibold))
            Text("Your library files were not deleted. Check the recovery log beside the store, free some disk space, or quit and try again.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Reveal Data Folder") {
                    if let dir = try? StoreLocation.dataDirectory() {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                }
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(AppTheme.Spacing.xLarge)
        .frame(width: 520)
    }
}
