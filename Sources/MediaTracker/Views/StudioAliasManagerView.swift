import SwiftUI
import SwiftData

struct StudioAliasManagerView: View {
    @Environment(\.colorScheme) var scheme
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \NetworkEntity.name) private var networks: [NetworkEntity]
    @Query(sort: \StudioAliasEntity.target) private var aliasEntities: [StudioAliasEntity]
    @AppStorage("studio_aliases") private var legacyAliases = ""

    @State private var showingAddGroup = false
    @State private var newGroupName = ""
    @State private var showAllNetworks = false

    private var availableNetworks: [String] {
        networks.map { $0.name }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            groupListSection
            addButtonSection
        }
        .padding(.horizontal, AppTheme.Spacing.medium)
        .padding(.vertical, AppTheme.Spacing.small)
        // 2A: Esc clears the group-name field first; second Esc collapses the row.
        .onExitCommand {
            guard showingAddGroup else { return }
            if !newGroupName.isEmpty {
                newGroupName = ""
            } else {
                showingAddGroup = false
            }
        }
    }

    @ViewBuilder
    private var groupListSection: some View {
        VStack(spacing: 12) {
            if aliasEntities.isEmpty {
                emptyGroupsView
            } else {
                ForEach(aliasEntities) { entity in
                    groupRow(entity: entity)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyGroupsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.3.group")
                .font(AppTheme.Font.title2)
            Text("No studio groups created.")
                .font(AppTheme.Font.label)
        }
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppTheme.Spacing.xLarge)
    }

    @ViewBuilder
    private func groupRow(entity: StudioAliasEntity) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            groupHeader(entity: entity)
            sourcePicker(entity: entity)
            logoPicker(entity: entity)
        }
        .padding(AppTheme.Spacing.medium)
        .background(AppTheme.Colors.surfaceGhost(for: scheme))
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.medium))
    }

    @ViewBuilder
    private func groupHeader(entity: StudioAliasEntity) -> some View {
        HStack {
            Text(entity.target)
                .font(AppTheme.Font.settingsRowTitle.bold())
            Spacer()
            Button { 
                modelContext.delete(entity)
                SaveCoordinator.shared.requestSave(modelContext)
            } label: {
                Image(systemName: "trash")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.red.opacity(0.8))
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -AppTheme.Spacing.medium)
            .accessibilityLabel("Delete alias for \(entity.target)")
        }
    }

    @ViewBuilder
    private func sourcePicker(entity: StudioAliasEntity) -> some View {
        let displayNetworks = showAllNetworks ? availableNetworks : Array(availableNetworks.prefix(20))
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(displayNetworks, id: \.self) { net in
                    let isSelected = entity.sources.contains(net)
                    Button {
                        if isSelected {
                            entity.sources.removeAll { $0 == net }
                            if entity.preferredLogoSource == net { entity.preferredLogoSource = nil }
                        } else {
                            entity.sources.append(net)
                        }
                        SaveCoordinator.shared.requestSave(modelContext)
                        FeedbackManager.shared.trigger(.click)
                    } label: {
                        Text(net)
                            .font(isSelected ? AppTheme.Font.caption : AppTheme.Font.label)
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                            .background(isSelected ? .secondary.opacity(0.15) : AppTheme.Colors.surfaceGhost(for: scheme))
                            .clipShape(Capsule())
                            .overlay {
                                if isSelected {
                                    Capsule().stroke(.secondary.opacity(0.3), lineWidth: 1)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
                if availableNetworks.count > 20 {
                    Button {
                        showAllNetworks.toggle()
                        FeedbackManager.shared.trigger(.click)
                    } label: {
                        Text(showAllNetworks ? "Show Less" : "+\(availableNetworks.count - 20) More")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, AppTheme.Spacing.small)
                            .padding(.vertical, AppTheme.Spacing.tiny)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private func logoPicker(entity: StudioAliasEntity) -> some View {
        if !entity.sources.isEmpty {
            HStack(spacing: 10) {
                Text("Logo Source:")
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.secondary)
                
                ForEach(entity.sources.sorted(), id: \.self) { src in
                    let isLogo = entity.preferredLogoSource == src
                    Button {
                        entity.preferredLogoSource = src
                        SaveCoordinator.shared.requestSave(modelContext)
                        FeedbackManager.shared.trigger(.click)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isLogo ? "checkmark.circle.fill" : "circle")
                                .font(AppTheme.Font.caption2)
                            Text(src)
                                .font(AppTheme.Font.caption)
                        }
                        .foregroundStyle(isLogo ? .secondary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .padding(.vertical, -AppTheme.Spacing.medium)
                    .accessibilityAddTraits(isLogo ? .isSelected : [])
                }
            }
            .padding(.top, AppTheme.Spacing.micro)
        }
    }

    @ViewBuilder
    private var addButtonSection: some View {
        if showingAddGroup {
            HStack {
                TextField("Group Name (e.g. Disney)", text: $newGroupName)
                    .textFieldStyle(.plain)
                    .padding(AppTheme.Spacing.small)
                    .background(AppTheme.Colors.surfaceGhost(for: scheme))
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.small))
                
                Button("Create") {
                    if !newGroupName.isEmpty {
                        let newEntity = StudioAliasEntity(target: newGroupName)
                        modelContext.insert(newEntity)
                        SaveCoordinator.shared.requestSave(modelContext)
                        newGroupName = ""
                        showingAddGroup = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                
                Button("Cancel") { showingAddGroup = false }
                    .buttonStyle(.plain)
                    .font(AppTheme.Font.caption)
                    .foregroundStyle(.secondary)
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        } else {
            Button {
                AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showingAddGroup = true }
            } label: {
                Label("Add New Group", systemImage: "plus.circle.fill")
                    .font(AppTheme.Font.body)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }
    
    static func migrateLegacyAliases(from legacy: String, into container: ModelContainer) {
        guard !legacy.isEmpty else { return }
        let ctx = ModelContext(container)
        guard ((try? ctx.fetch(FetchDescriptor<StudioAliasEntity>())) ?? []).isEmpty else { return }

        let lines = legacy.components(separatedBy: .newlines)
        for line in lines where line.contains("=") {
            let mainParts = line.components(separatedBy: "|")
            let aliasPart = mainParts[0]
            let logoPart = mainParts.count > 1 ? mainParts[1] : nil
            let sides = aliasPart.components(separatedBy: "=")
            guard sides.count >= 2 else { continue }
            let target = sides[0].trimmingCharacters(in: .whitespaces)
            let sources = sides[1].commaSeparatedValues
            var preferredLogoSource: String? = nil
            if let logoStr = logoPart, logoStr.contains("Logo:") {
                preferredLogoSource = logoStr.components(separatedBy: "Logo:").last?.trimmingCharacters(in: .whitespaces)
            }
            ctx.insert(StudioAliasEntity(target: target, sources: sources, preferredLogoSource: preferredLogoSource))
        }
        ctx.saveReportingFailure()
    }
}
