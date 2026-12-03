import SwiftUI

struct ScrollingHStack<Content: View>: View {
    let space: String
    var spacing: CGFloat = AppTheme.Spacing.large
    var state: CarouselScrollState
    @ViewBuilder let content: () -> Content

    @State private var tracker = ScrollTracker()
    @State private var scrollTask: Task<Void, Never>?

    private let velocityThreshold: CGFloat = 30
    /// Progress-bar updates only — higher threshold = fewer observation pings.
    private let progressDeltaThreshold: Double = 0.02

    @State private var isHoveringRow = false
    @State private var isScrollable = false
    @State private var scrollPosition = ScrollPosition(edge: .leading)

    var body: some View {
        ZStack {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: spacing) {
                    content()
                }
                .padding(.horizontal, AppTheme.Spacing.pageMargin)
                .padding(.vertical, AppTheme.Spacing.medium - 1)
            }
            .scrollPosition($scrollPosition)
            .scrollBounceBehavior(.basedOnSize)
            // Disable clip only while idle (cards can bleed slightly); during a
            // fast-scroll gesture clipping is cheaper than per-frame clip revalidation.
            .scrollClipDisabled(!state.isFastScrolling)

            // Mouse Scroll Assist Chevrons: subtle floating arrows on hover
            if isHoveringRow && isScrollable {
                HStack {
                    if state.progress > 0.02 {
                        carouselScrollArrow(direction: .left) {
                            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                scrollBy(delta: -480)
                            }
                        }
                    }
                    Spacer()
                    if state.progress < 0.98 {
                        carouselScrollArrow(direction: .right) {
                            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                scrollBy(delta: 480)
                            }
                        }
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.small)
                .transition(.opacity)
            }
        }
        .onHover { isHoveringRow = $0 }
        .onScrollGeometryChange(for: ScrollGeometry.self) { geo in
            geo
        } action: { _, geo in
            let contentWidth = geo.contentSize.width - geo.containerSize.width
            let maxScroll = max(1, contentWidth)
            let scrollable = contentWidth > 1
            // A per-frame State write would invalidate the whole row even when
            // the value did not change.
            if isScrollable != scrollable { isScrollable = scrollable }
            // contentOffset.x grows from 0 → positive as you scroll right.
            // (The old minX preference went negative — do not negate here.)
            let offsetX = geo.contentOffset.x
            tracker.currentOffsetX = offsetX
            let newProgress = min(1.0, Double(max(0, offsetX) / maxScroll))
            if newProgress == 0.0 || newProgress == 1.0 || abs(state.progress - newProgress) > progressDeltaThreshold {
                state.progress = newProgress
            }

            let now = Date()
            let dt = max(now.timeIntervalSince(tracker.lastTimestamp), 1.0 / 120.0)
            let velocity = abs(offsetX - tracker.lastOffsetX) / CGFloat(dt)
            tracker.lastOffsetX = offsetX
            tracker.lastTimestamp = now

            if velocity > velocityThreshold && !state.isFastScrolling {
                state.isFastScrolling = true
            }

            // One debounce task per gesture, not one per geometry frame. The task
            // waits until the last timestamp is quiet, then clears the fast-scroll
            // state; a new frame only refreshes `lastTimestamp`.
            if scrollTask == nil {
                scrollTask = Task { @MainActor in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard !Task.isCancelled else { return }
                        if Date().timeIntervalSince(tracker.lastTimestamp) >= 0.15 {
                            state.isFastScrolling = false
                            scrollTask = nil
                            return
                        }
                    }
                }
            }
        }
    }

    private func scrollBy(delta: CGFloat) {
        let newX = max(0, tracker.currentOffsetX + delta)
        scrollPosition.scrollTo(point: CGPoint(x: newX, y: 0))
    }

    private enum ScrollDirection {
        case left, right
    }

    @ViewBuilder
    private func carouselScrollArrow(direction: ScrollDirection, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: direction == .left ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background {
                    Circle().fill(Color.black.opacity(0.65))
                }
                .overlay {
                    Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.8)
                }
                .shadow(color: Color.black.opacity(0.35), radius: 6, y: 3)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .padding(-AppTheme.Spacing.mini)
        .accessibilityLabel(direction == .left ? "Scroll left" : "Scroll right")
    }
}

/// Non-observed scroll bookkeeping.
///
/// These values change on every scroll frame; keeping them in `@State` invalidated
/// the whole card row even though the body never renders them. Only threshold
/// crossings are published through `CarouselScrollState`.
final class ScrollTracker {
    var currentOffsetX: CGFloat = 0
    var lastOffsetX: CGFloat = 0
    var lastTimestamp: Date = .distantPast
}
