import SwiftUI
import SwiftData

struct TasteToggle: View {
    @Bindable var item: MediaItem
    let themeColor: Color
    @Environment(\.colorScheme) var colorScheme
    
    var body: some View {
        if item.modelContext != nil {
            // Segmented control: one dynamic-width capsule behind all three
            // options instead of three separate pill backgrounds.
            HStack(spacing: 3) {
                TastePill(
                    label: "Love",
                    icon: "heart",
                    isSelected: item.taste == .love,
                    activeColor: .red,
                    action: { setTaste(.love) }
                )

                TastePill(
                    label: "Like",
                    icon: "hand.thumbsup",
                    isSelected: item.taste == .like,
                    activeColor: .blue,
                    action: { setTaste(.like) }
                )

                TastePill(
                    label: "Dislike",
                    icon: "hand.thumbsdown",
                    isSelected: item.taste == .dislike,
                    activeColor: .gray,
                    action: { setTaste(.dislike) }
                )
            }
            .padding(AppTheme.Spacing.micro)
            .background {
                Capsule().fill(AppTheme.Colors.surfaceSubtle(for: colorScheme))
            }
            .overlay {
                Capsule().stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 0.8)
            }
            .clipShape(Capsule())
        }
    }
    
    private func setTaste(_ val: TasteValue) {
        guard let change = LibraryCommands.setTaste(val, on: item) else { return }

        FeedbackManager.shared.trigger(
            change.isRemoving ? .click : {
                switch change.selectedValue {
                case .love: return .tasteLove
                case .like: return .tasteLike
                case .dislike: return .tasteDislike
                case .none: return .click
                }
            }()
        )
        Task { @MainActor in
            AppErrorState.shared.showToast(
                change.isRemoving ? "Rating removed" : change.selectedValue.rawValue,
                style: .success
            )
        }
    }
}

#Preview("Taste Toggle") {
    VStack {
        Text("Rate this title:")
            .font(.headline)
        TasteToggle(item: MediaItem(id: "tt1", title: "Test Movie", overview: "A test movie", type: .movie), themeColor: .blue)
    }
    .padding()
    .modelContainer(try! ModelContainer(for: MediaItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
}

struct TastePill: View {
    let label: String
    let icon: String
    let isSelected: Bool
    let activeColor: Color
    let action: () -> Void
    @Environment(\.colorScheme) var colorScheme
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: AppTheme.Spacing.mini) {
                Image(systemName: isSelected ? "\(icon).fill" : icon)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: isSelected)
                Text(label)
                    .contentTransition(.opacity)
            }
            .font(AppTheme.Font.caption.weight(isSelected ? .bold : .semibold))
            .padding(.horizontal, AppTheme.Spacing.compact)
            .padding(.vertical, AppTheme.Spacing.mini)
            .foregroundStyle(isSelected ? .white : (isHovered ? .primary : .primary.opacity(0.8)))
            .background {
                // Opacity fill so select/deselect crossfades under one spring —
                // a bare `if isSelected { color }` pops with no interpolation.
                activeColor
                    .opacity(isSelected ? 1 : (isHovered ? 0.12 : 0))
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .scaleEffect(isSelected ? 1.04 : (isHovered ? 1.02 : 1.0))
            .shadow(color: isSelected ? activeColor.opacity(0.3) : .clear, radius: 4, y: 1.5)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -AppTheme.Spacing.compact)
        }
        .buttonStyle(.interactive(feedback: nil))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        // One spring drives hover + selection so enter, exit, and taste change stay in sync.
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isHovered)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: isSelected)
    }
}

struct TasteBadgeView: View {
    let tasteValue: String?
    var size: CGFloat = 4.5
    var padding: CGFloat = 2

    var body: some View {
        switch tasteValue {
        case "Loved", "Love":
            badge("heart.fill", color: .pink)
        case "Liked", "Like":
            badge("hand.thumbsup.fill", color: .blue)
        case "Disliked", "Dislike":
            badge("hand.thumbsdown.fill", color: .gray)
        default:
            EmptyView()
        }
    }

    private func badge(_ icon: String, color: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(.white)
            .padding(padding)
            .background(color.opacity(0.9), in: Circle())
            .padding(padding)
    }
}
