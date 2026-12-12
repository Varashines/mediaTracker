import SwiftUI

struct StaggerModifier: ViewModifier {
    let index: Int
    var isFastScrolling: Bool = false
    var modulo: Int = 8
    var delayPerStep: TimeInterval = 0.05
    var verticalOffset: CGFloat = 8

    @State private var hasAppeared = false
    /// Must be a stored property: a wrapper declared inside `body` never receives
    /// environment updates, so the fast-scroll skip would never engage.
    @Environment(\.isFastScrolling) private var envFast

    func body(content: Content) -> some View {
        // Ambient env fast-scroll skips the entrance stagger entirely — the
        // modifier already defaults isFastScrolling=false for non-carousel use.
        let skipAnimation = index >= modulo * 2 || envFast
        content
            .opacity(hasAppeared || isFastScrolling || skipAnimation ? 1 : 0)
            .offset(y: hasAppeared || isFastScrolling || skipAnimation ? 0 : verticalOffset)
            .onAppear {
                if isFastScrolling || hasAppeared || skipAnimation {
                    hasAppeared = true
                    return
                }
                withAnimation(AppTheme.Animation.springGentle.delay(Double(index % modulo) * delayPerStep)) {
                    hasAppeared = true
                }
            }
    }
}
