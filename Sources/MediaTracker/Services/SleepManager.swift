import AppKit
import SwiftUI

@MainActor
@Observable
class SleepManager {
    static let shared = SleepManager()
    
    var isAsleep: Bool = false
    var isIdle: Bool = false
    var purgeDataCache: (() -> Void)?
    private var lastInteractionDate: Date = Date()
    private var idleWorkItem: DispatchWorkItem?
    private var sleepWorkItem: DispatchWorkItem?
    private var purgeWorkItem: DispatchWorkItem?
    private let sleepThreshold: TimeInterval = 120 // 2 minutes
    private let idleThreshold: TimeInterval = 60 // 1 minute for silent syncs
    private var activeSleepAssertions: [UUID: (reason: String, activity: NSObjectProtocol?)] = [:]

    var isSleepBlocked: Bool { !activeSleepAssertions.isEmpty }
    
    private init() {
        setupInteractionMonitor()
        scheduleIdleCheck()
    }

    /// Prevents both macOS system/display sleep and the in-app sleep mode for long-running operations like library imports.
    func beginPreventingSleep(reason: String) -> UUID {
        let id = UUID()
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled, .suddenTerminationDisabled],
            reason: reason
        )
        activeSleepAssertions[id] = (reason: reason, activity: activity)
        if isAsleep {
            resetTimer()
        }
        AppLogger.info("🛡️ Sleep prevented: '\(reason)' (active assertions: \(activeSleepAssertions.count))", logger: AppLogger.background)
        return id
    }

    /// Releases a sleep prevention assertion.
    func endPreventingSleep(id: UUID) {
        guard let entry = activeSleepAssertions.removeValue(forKey: id) else { return }
        if let activity = entry.activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        resetTimer()
        AppLogger.info("🛡️ Sleep assertion released: '\(entry.reason)' (active assertions: \(activeSleepAssertions.count))", logger: AppLogger.background)
    }
    
    private func scheduleIdleCheck() {
        idleWorkItem?.cancel()
        sleepWorkItem?.cancel()
        
        let idleItem = DispatchWorkItem { [weak self] in
            self?.checkIdleState()
        }
        let sleepItem = DispatchWorkItem { [weak self] in
            self?.checkIdleState()
        }
        
        idleWorkItem = idleItem
        sleepWorkItem = sleepItem
        
        DispatchQueue.main.asyncAfter(deadline: .now() + idleThreshold, execute: idleItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + sleepThreshold, execute: sleepItem)
    }

    private func checkIdleState() {
        let now = Date()
        let timeSinceInteraction = now.timeIntervalSince(lastInteractionDate)

        // 1. Handle "Idle" (Untouched for 60s, good for background syncs)
        if !isIdle && timeSinceInteraction >= idleThreshold {
            isIdle = true
            AppLogger.info("🕒 App became idle. Background tasks prioritized.", logger: AppLogger.background)
            BackgroundTaskManager.shared.handleIdleStateChange(isIdle: true)
        } else if isIdle && timeSinceInteraction < idleThreshold {
            isIdle = false
            BackgroundTaskManager.shared.handleIdleStateChange(isIdle: false)
        }

        // 2. Handle "Sleep" (Untouched for 120s, locks UI)
        let preventSleep = PreferenceStore.shared.bool(AppPreference.preventSleepMode)
        guard !isAsleep && !preventSleep && !isSleepBlocked else { return }
        
        if timeSinceInteraction >= sleepThreshold {
            enterSleepMode()
        }
    }
    
    func resetTimer() {
        lastInteractionDate = Date()
        if isIdle { isIdle = false }
        if isAsleep {
            purgeWorkItem?.cancel()
            purgeWorkItem = nil
            AppTheme.Animation.with(AppTheme.Animation.wakeTransition) {
                isAsleep = false
            }
            // Reschedule idle/sleep checks
            scheduleIdleCheck()
            updateWindowChrome()
            AppLogger.info("🌅 App woke up from sleep mode.", logger: AppLogger.background)
        } else {
            // Reschedule the timers since interaction occurred
            scheduleIdleCheck()
        }
    }
    
    func forceSleep() {
        guard !isSleepBlocked else { return }
        enterSleepMode()
    }
    
    private func enterSleepMode() {
        guard !isAsleep && !isSleepBlocked else { return }
        AppTheme.Animation.with(AppTheme.Animation.sleepTransition) {
            isAsleep = true
        }
        // Cancel pending checks — no need while asleep
        idleWorkItem?.cancel()
        sleepWorkItem?.cancel()
        updateWindowChrome()
        // Purge after the overlay has covered the window. Running it on the same
        // frame as the fade cleared images that were still visibly on screen.
        let purge = DispatchWorkItem { [weak self] in
            guard let self, self.isAsleep else { return }
            self.purgeDataCache?()
            self.purgeWorkItem = nil
        }
        purgeWorkItem = purge
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: purge)
        AppLogger.info("💤 App entered sleep mode due to inactivity. UI interactions throttled.", logger: AppLogger.background)
    }
    
    private var eventMonitor: Any?
    private var windowObserver: (any NSObjectProtocol)?
    private let eventMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .mouseMoved, .scrollWheel]

    private func setupInteractionMonitor() {
        #if os(macOS)
        // macOS does not deliver .mouseMoved events unless the window explicitly opts in.
        // Observe the main window so we can enable it as soon as it appears.
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enableMouseMoveTracking()
            }
        }
        // Fire once in case the main window already exists (e.g. app restored state).
        Task { @MainActor [weak self] in
            self?.enableMouseMoveTracking()
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: eventMask) { [weak self] event in
            guard let self = self, let main = NSApp?.mainWindow, event.window == main else {
                return event
            }

            // While asleep, ONLY explicit mouse clicks or keypresses wake the app.
            // Mouse movements (.mouseMoved) and scrolls (.scrollWheel) are ignored.
            if self.isAsleep {
                if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown || event.type == .keyDown {
                    self.lastInteractionDate = Date()
                    self.resetTimer()
                }
                return event
            }

            let now = Date()

            // While awake, debounce high-frequency streams (.mouseMoved and .scrollWheel) to 1 Hz.
            // A trackpad scroll fires at 60-120 Hz; resetting the 60s timer on every tick
            // causes ~240 main-thread work-item allocations/cancellations per second.
            if event.type == .mouseMoved || event.type == .scrollWheel {
                let elapsed = now.timeIntervalSince(self.lastInteractionDate)
                if elapsed < 1.0 {
                    return event
                }
            }

            self.lastInteractionDate = now
            self.resetTimer()
            return event
        }
        #endif
    }

    private func enableMouseMoveTracking() {
        #if os(macOS)
        guard let window = NSApp?.mainWindow else { return }
        window.acceptsMouseMovedEvents = true
        #endif
    }

    @MainActor
    private func updateWindowChrome() {
        #if os(macOS)
        guard let window = NSApp?.mainWindow else { return }
        // Match the SwiftUI fade instead of snapping chrome in during it. The
        // toolbar was appearing at full opacity over a content view that was still
        // transparent, which read as a flash rather than part of the wake.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = AppThemeCoordinator.isReducingVisualEffects
                ? 0
                : (isAsleep ? 0.6 : 0.24)
            window.titlebarAppearsTransparent = isAsleep
            window.titleVisibility = isAsleep ? .hidden : .visible
            window.toolbar?.isVisible = !isAsleep
        }
        #endif
    }
}

// Phase 4: Environment Injection for Decoupling
private struct SleepManagerKey: EnvironmentKey {
    static var defaultValue: SleepManager {
        MainActor.assumeIsolated { SleepManager.shared }
    }
}

extension EnvironmentValues {
    var sleepManager: SleepManager {
        get { self[SleepManagerKey.self] }
        set { self[SleepManagerKey.self] = newValue }
    }
}

struct SleepOverlayModifier: ViewModifier {
    @Environment(\.sleepManager) var sleepManager
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        ZStack {
            content
                .disabled(sleepManager.isAsleep)
                // A full-window blur was installed permanently at the root: it
                // forced an offscreen pass even at radius zero and kept the live
                // page rendering while asleep. Hide the page behind the sleep
                // surface instead; the snapshot and caches remain in memory.
                .opacity(sleepManager.isAsleep ? 0 : 1)
                .animation(
                    sleepManager.isAsleep
                        ? AppTheme.Animation.adaptive(AppTheme.Animation.sleepTransition)
                        : AppTheme.Animation.adaptive(AppTheme.Animation.wakeTransition),
                    value: sleepManager.isAsleep
                )

            if sleepManager.isAsleep {
                ZStack {
                    Color.black.opacity(0.3)

                    VStack(spacing: 20) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: 60))
                            .foregroundStyle(.secondary)

                        Text("App is in Sleep Mode")
                            .font(.title2.bold())
                            .foregroundStyle(.secondary)

                        Text("Click anywhere or press any key to wake up")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(AppTheme.Spacing.pageMargin)
                    .background {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                            .fill(AppThemeCoordinator.isReducingVisualEffects
                                ? AnyShapeStyle(AppTheme.Colors.background(for: colorScheme))
                                : AnyShapeStyle(.ultraThinMaterial))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card))
                    .overlay {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.card)
                            .stroke(.white.opacity(0.1), lineWidth: 1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.all)
                .contentShape(Rectangle())
                .onTapGesture {
                    sleepManager.resetTimer()
                }
                .transition(.opacity)
            }
        }
    }
}

extension View {
    func sleepModeSupport() -> some View {
        self.modifier(SleepOverlayModifier())
    }
}
