import SwiftUI
import Observation
import AppKit

@MainActor
@Observable
class AppErrorState {
    static let shared = AppErrorState()
    
    var currentToast: Toast?
    var isImporting = false
    var storeRecoveredFromMigrationFailure = false
    private var dismissTask: Task<Void, Never>?
    /// Toasts raised while one is visible; shown in order when the current
    /// toast dismisses. Capped — oldest pending is dropped beyond 3.
    private var pendingToasts: [Toast] = []
    private static let pendingCap = 3

    private init() {}
    
    struct Toast: Identifiable, Equatable {
        let id: UUID
        let message: String
        let style: ToastStyle
        let duration: Double
        let undoAction: (@MainActor () -> Void)?

        init(message: String, style: ToastStyle, duration: Double, undoAction: (@MainActor () -> Void)? = nil) {
            self.id = UUID()
            self.message = message
            self.style = style
            self.duration = duration
            self.undoAction = undoAction
        }

        static func == (lhs: Toast, rhs: Toast) -> Bool {
            lhs.id == rhs.id
        }
    }
    
    enum ToastStyle {
        case info
        case success
        case warning
        case error
        
        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }
        
        var color: Color {
            switch self {
            case .info: return .blue
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }
    }
    
    func showToast(_ message: String, style: ToastStyle = .info, duration: Double = 3.5, undoAction: (@MainActor () -> Void)? = nil) {
        // Suppress duplicate spam: if the identical message is already visible,
        // don't restart or stack it (paginated fetch failures etc.).
        if let current = currentToast, current.message == message, current.style == style {
            return
        }
        let toast = Toast(message: message, style: style, duration: duration, undoAction: undoAction)

        if currentToast != nil {
            pendingToasts.append(toast)
            if pendingToasts.count > Self.pendingCap {
                pendingToasts.removeFirst(pendingToasts.count - Self.pendingCap)
            }
            return
        }
        presentNow(toast)
    }

    private func presentNow(_ toast: Toast) {
        dismissTask?.cancel()

        AppTheme.Animation.with(AppTheme.Animation.springGentle) {
            currentToast = toast
        }
        announceForVoiceOver(toast)

        let toastID = toast.id
        dismissTask = Task {
            try? await Task.sleep(for: .seconds(toast.duration))
            guard !Task.isCancelled, self.currentToast?.id == toastID else { return }
            self.advanceToNextToast()
        }
    }

    /// Dismiss the visible toast and show the next queued one, if any.
    private func advanceToNextToast() {
        AppTheme.Animation.with(AppTheme.Animation.springGentle) {
            currentToast = nil
        }
        if !pendingToasts.isEmpty {
            let next = pendingToasts.removeFirst()
            // Slight beat between toasts so consecutive animations read as two.
            dismissTask = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                self.presentNow(next)
            }
        }
    }

    private func announceForVoiceOver(_ toast: Toast) {
        // No-op when VoiceOver isn't running; announced when it is.
        // NSApp is nil in non-app processes (unit tests) — guard before touching it.
        // "AXAnnouncement" is the HIServices announcement-text key — Swift's
        // NotificationUserInfoKey has no static case for it on macOS.
        guard NSApp != nil else { return }
        let element = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView
        guard let element else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [NSAccessibility.NotificationUserInfoKey(rawValue: "AXAnnouncement"): toast.message]
        )
    }
    
    func surfaceError(_ message: String) {
        showToast(message, style: .error)
    }

    func dismissCurrentToast() {
        dismissTask?.cancel()
        advanceToNextToast()
    }
    
    func handleError(_ error: Error, message: String? = nil) {
        let finalMessage = message ?? error.localizedDescription
        surfaceError(finalMessage)
        AppLogger.error("Error caught: \(error)")
    }
}

extension View {
    func appErrorToast(state: AppErrorState) -> some View {
        ZStack {
            self
            
            VStack {
                Spacer()
                if let toast = state.currentToast {
                    ToastView(toast: toast)
                        .padding(.bottom, AppTheme.Spacing.pageMargin)
                        .transition(
                            AppThemeCoordinator.isReducingVisualEffects
                                ? .opacity
                                : .move(edge: .bottom).combined(with: .opacity)
                        )
                }
            }
            .zIndex(1000)
        }
    }
}

struct ToastView: View {
    let toast: AppErrorState.Toast

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: toast.style.icon)
                .foregroundStyle(toast.style.color)
                .font(.system(size: 18, weight: .bold))

            Text(toast.message)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)

            if let undo = toast.undoAction {
                Button {
                    undo()
                    AppErrorState.shared.dismissCurrentToast()
                } label: {
                    Text("Undo")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(toast.style.color)
                }
                .buttonStyle(.interactive(feedback: nil))
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, AppTheme.Spacing.grid)
        .padding(.vertical, AppTheme.Spacing.small)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 5)
        }
        .overlay {
            Capsule()
                .stroke(toast.style.color.opacity(0.2), lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
    }

    private var accessibilityDescription: String {
        var parts = [toast.message]
        if toast.undoAction != nil { parts.append("Undo available") }
        return parts.joined(separator: ", ")
    }
}
