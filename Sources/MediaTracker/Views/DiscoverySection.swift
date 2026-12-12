import SwiftUI

struct DiscoverySection<HeaderAccessory: View>: View {
    let title: String
    let icon: String
    let nodes: [DiscoveryNode]
    let style: DiscoveryCardStyle
    var subtitle: String? = nil
    var isFeatured = false
    var limit: Int? = nil
    @ViewBuilder var headerAccessory: () -> HeaderAccessory
    let onSelected: (DiscoveryNode) -> Void
    
    @State private var isExpanded = false
    @Environment(\.isFastScrolling) private var isFastScrolling
    
    var sectionColor: Color {
        switch title {
        case "Genres": return .indigo
        case "Languages": return .teal
        case "Recent Activity": return AppTheme.Colors.accent
        default: return .gray
        }
    }
    
    private var displayedNodes: [DiscoveryNode] {
        guard let limit, !isExpanded else { return nodes }
        return Array(nodes.prefix(limit))
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
            HStack(spacing: 0) {
                SectionHeader(title: title, icon: icon, iconColor: sectionColor, subtitle: subtitle)
                
                headerAccessory()
                    .padding(.leading, AppTheme.Spacing.small)
                
                Spacer()
                
                if let limit, nodes.count > limit {
                    Button {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) { isExpanded.toggle() }
                    } label: {
                        Text(isExpanded ? "Less" : "+\(nodes.count - limit)")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(.vertical, -AppTheme.Spacing.medium)
                    .padding(.trailing, AppTheme.Spacing.pageMargin)
                    .accessibilityLabel(isExpanded ? "Show fewer \(title)" : "Show all \(nodes.count) \(title)")
                }
            }
            
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 200), spacing: AppTheme.Spacing.large)], spacing: AppTheme.Spacing.large) {
                ForEach(Array(displayedNodes.enumerated()), id: \.element.id) { index, node in
                    DiscoveryCard(node: node, style: style, baseColor: sectionColor) { onSelected(node) }
                        .modifier(StaggerModifier(index: index))
                }
            }
            .padding(.horizontal, AppTheme.Spacing.pageMargin)
        }
        .padding(.vertical, isFeatured ? AppTheme.Spacing.medium : 0)
        .background {
            if isFeatured {
                RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                    .fill(sectionColor.opacity(0.07))
                    .overlay {
                        RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                            .stroke(sectionColor.opacity(0.16), lineWidth: 0.5)
                    }
                    .padding(.horizontal, AppTheme.Spacing.large)
            }
        }
    }
}

// MARK: - No-Accessory Convenience

extension DiscoverySection where HeaderAccessory == EmptyView {
    init(title: String, icon: String, nodes: [DiscoveryNode], style: DiscoveryCardStyle, subtitle: String? = nil, isFeatured: Bool = false, limit: Int? = nil, onSelected: @escaping (DiscoveryNode) -> Void) {
        self.title = title
        self.icon = icon
        self.nodes = nodes
        self.style = style
        self.subtitle = subtitle
        self.isFeatured = isFeatured
        self.limit = limit
        self.headerAccessory = { EmptyView() }
        self.onSelected = onSelected
    }
}
