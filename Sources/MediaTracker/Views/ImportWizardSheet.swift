import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ImportWizardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme

    enum WizardStep {
        case selectFile
        case preview
        case strategy
        case progress
        case summary
    }

    enum ImportPhase {
        case localRestore
        case metadataEnrichment
    }

    @State private var currentStep: WizardStep = .selectFile
    @State private var currentPhase: ImportPhase = .localRestore
    @State private var backupSource: LibraryBackupSource?
    @State private var backupSummary: LibraryBackupSummary?
    @State private var existingMatchCount: Int = 0
    @State private var newItemsCount: Int = 0
    @State private var selectedStrategy: ImportConflictStrategy = .merge
    @State private var progressInfo: ImportProgress?
    @State private var enrichmentProcessed: Int = 0
    @State private var enrichmentTotal: Int = 0
    @State private var enrichmentCurrentTitle: String = ""
    @State private var sleepAssertionID: UUID?
    @State private var importTask: Task<Void, Never>?
    @State private var analysisTask: Task<Void, Never>?
    @State private var isAnalyzing: Bool = false
    @State private var errorMessage: String?
    @State private var showFileImporter: Bool = false

    private var stepProgress: (current: Int, total: Int) {
        let current: Int
        switch currentStep {
        case .selectFile: current = 1
        case .preview: current = 2
        case .strategy: current = 3
        case .progress: current = 4
        case .summary: current = 5
        }
        return (current, 5)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: AppTheme.Spacing.small) {
                ZStack {
                    Circle()
                        .fill(AppTheme.Colors.accent.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: "square.and.arrow.down.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(AppTheme.Colors.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Import Library Backup")
                        .font(AppTheme.Font.bodyBold)
                        .foregroundStyle(.primary)
                    Text("Restore items and collections from a MediaTracker backup")
                        .font(AppTheme.Font.label)
                        .foregroundStyle(.secondary)
                    Text("Step \(stepProgress.current) of \(stepProgress.total)")
                        .font(AppTheme.Font.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if currentStep != .progress {
                    Button(action: {
                        cancelImport()
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(AppTheme.Font.bodyLarge)
                            .foregroundStyle(.tertiary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    .contentShape(Circle())
                }
            }
            .padding(AppTheme.Spacing.large)

            Divider()

            // Step Content
            VStack {
                switch currentStep {
                case .selectFile:
                    selectFileView
                case .preview:
                    previewView
                case .strategy:
                    strategyView
                case .progress:
                    progressView
                case .summary:
                    summaryView
                }
            }
            .padding(AppTheme.Spacing.large)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            .animation(AppTheme.Animation.adaptive(AppTheme.Animation.easeInOut), value: stepProgress.current)

            Divider()

            // Navigation Bar
            HStack {
                if currentStep == .preview || currentStep == .strategy {
                    Button("Back") {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            if currentStep == .strategy {
                                currentStep = .preview
                            } else if currentStep == .preview {
                                currentStep = .selectFile
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                switch currentStep {
                case .selectFile:
                    Button("Choose File...") {
                        showFileImporter = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.Colors.accent)

                case .preview:
                    Button("Next: Choose Strategy") {
                        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                            currentStep = .strategy
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.Colors.accent)

                case .strategy:
                    Button("Start Import") {
                        startImportProcess()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.Colors.accent)

                case .progress:
                    Button("Cancel Import") {
                        cancelImport()
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(Color.semanticRed(for: colorScheme))

                case .summary:
                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.Colors.accent)
                }
            }
            .padding(AppTheme.Spacing.large)
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 500, idealHeight: 560)
        .background(AppTheme.Colors.background(for: colorScheme))
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.mediaTrackerBackup, .json]) { result in
            switch result {
            case .success(let url):
                analyzeFile(at: url)
            case .failure(let error):
                errorMessage = "Failed to select file: \(error.localizedDescription)"
            }
        }
    }

    // Step 1: Select File
    private var selectFileView: some View {
        VStack(spacing: AppTheme.Spacing.large) {
            ZStack {
                RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                    .stroke(style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .foregroundStyle(AppTheme.Colors.accent.opacity(0.4))
                    .background(
                        RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                            .fill(AppTheme.Colors.cardFill(for: colorScheme))
                    )

                VStack(spacing: AppTheme.Spacing.medium) {
                    Image(systemName: "doc.badge.plus")
                        .font(.system(size: 40))
                        .foregroundStyle(AppTheme.Colors.accent)

                    VStack(spacing: 4) {
                        Text("Select a MediaTracker Backup")
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(.primary)
                        Text("Supported formats: MediaTracker backup (.mtbackup) or JSON")
                            .font(AppTheme.Font.label)
                            .foregroundStyle(.secondary)
                    }

                    if isAnalyzing {
                        HStack(spacing: AppTheme.Spacing.small) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Analyzing backup...")
                                .font(AppTheme.Font.label)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(AppTheme.Spacing.xLarge)
            }
            .frame(height: 220)

            if let error = errorMessage {
                HStack(spacing: AppTheme.Spacing.small) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.semanticRed(for: colorScheme))
                    Text(error)
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(Color.semanticRed(for: colorScheme))
                }
            }
        }
    }

    // Step 2: Inspection & Preview
    private var previewView: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
            if let summary = backupSummary {
                GlassCard(color: AppTheme.Colors.accent, isHovered: false) {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                        HStack {
                            Label("Backup Inspection", systemImage: "checkmark.seal.fill")
                                .font(AppTheme.Font.bodyBold)
                                .foregroundStyle(AppTheme.Colors.accent)
                            Spacer()
                            Text("Format Version \(summary.version)")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                        }

                        Divider()

                        HStack(spacing: AppTheme.Spacing.large) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Total Items")
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(summary.itemCount)")
                                    .font(AppTheme.Font.title2)
                            }

                            Divider().frame(height: 30)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Collections")
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(summary.collectionCount)")
                                    .font(AppTheme.Font.title2)
                            }

                            Divider().frame(height: 30)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("New vs Existing")
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(newItemsCount) new · \(existingMatchCount) match")
                                    .font(AppTheme.Font.bodyMedium)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                    .padding(AppTheme.Spacing.medium)
                }

                VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                    Text("Sample Items in Backup:")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)

                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(summary.sampleItems) { item in
                                HStack {
                                    Image(systemName: item.type == "Movie" ? "film.fill" : "tv.fill")
                                        .foregroundStyle(.secondary)
                                    Text(item.title)
                                        .font(AppTheme.Font.label)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(item.state.capitalized)
                                        .font(AppTheme.Font.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, AppTheme.Spacing.micro)
                                .padding(.horizontal, AppTheme.Spacing.tiny)
                                .background(AppTheme.Colors.cardFill(for: colorScheme))
                                .cornerRadius(6)
                            }
                        }
                    }
                    .frame(height: 120)
                }
            }
        }
    }

    // Step 3: Strategy Selection
    private var strategyView: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
            Text("How should existing duplicate titles be handled?")
                .font(AppTheme.Font.bodyBold)
                .foregroundStyle(.primary)

            VStack(spacing: AppTheme.Spacing.small) {
                ForEach(ImportConflictStrategy.allCases) { strategy in
                    Button(action: {
                        selectedStrategy = strategy
                    }) {
                        HStack(alignment: .top, spacing: AppTheme.Spacing.medium) {
                            Image(systemName: selectedStrategy == strategy ? "largecircle.fill.circle" : "circle")
                                .font(AppTheme.Font.bodyLarge)
                                .foregroundStyle(selectedStrategy == strategy ? AnyShapeStyle(AppTheme.Colors.accent) : AnyShapeStyle(HierarchicalShapeStyle.tertiary))
                                .padding(.top, AppTheme.Spacing.micro)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(strategy.title)
                                    .font(AppTheme.Font.bodyMedium)
                                    .foregroundStyle(.primary)
                                Text(strategy.description)
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()
                        }
                        .padding(AppTheme.Spacing.medium)
                        .background(
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                .fill(selectedStrategy == strategy ? AppTheme.Colors.accent.opacity(0.1) : AppTheme.Colors.cardFill(for: colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: AppTheme.Radius.medium)
                                .stroke(selectedStrategy == strategy ? AppTheme.Colors.accent.opacity(0.5) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedStrategy == strategy ? .isSelected : [])
                }
            }
        }
    }

    // Step 4: Two-Phase Progress Dashboard
    private var progressView: some View {
        VStack(spacing: AppTheme.Spacing.large) {
            Spacer()

            VStack(spacing: AppTheme.Spacing.medium) {
                // Phase 1 Card: Local Database Restore
                VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                    HStack {
                        Image(systemName: currentPhase == .metadataEnrichment ? "checkmark.circle.fill" : "cylinder.split.1x2.fill")
                            .foregroundStyle(currentPhase == .metadataEnrichment ? Color.semanticGreen(for: colorScheme) : AppTheme.Colors.accent)
                        Text("Phase 1: Restoring Database & Watch History")
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(.primary)
                        Spacer()
                        if currentPhase == .metadataEnrichment {
                            Text("Complete")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(Color.semanticGreen(for: colorScheme))
                        }
                    }

                    if let info = progressInfo {
                        ProgressView(value: Double(info.processedCount), total: Double(max(1, info.totalCount)))
                            .tint(currentPhase == .metadataEnrichment ? Color.semanticGreen(for: colorScheme) : AppTheme.Colors.accent)

                        HStack {
                            Text("Restored \(info.processedCount) of \(info.totalCount) items")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((Double(info.processedCount) / Double(max(1, info.totalCount))) * 100))%")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(AppTheme.Spacing.large)
                .background(AppTheme.Colors.cardFill(for: colorScheme))
                .cornerRadius(AppTheme.Radius.medium)

                // Phase 2 Card: TMDB/TVMaze Metadata Enrichment
                VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                    HStack {
                        Image(systemName: currentPhase == .metadataEnrichment ? "sparkles" : "clock")
                            .foregroundStyle(currentPhase == .metadataEnrichment ? AppTheme.Colors.accent : .secondary)
                        Text("Phase 2: Enriching Metadata, Cast, Episodes & Providers")
                            .font(AppTheme.Font.bodyBold)
                            .foregroundStyle(currentPhase == .metadataEnrichment ? .primary : .secondary)
                        Spacer()
                        if currentPhase == .localRestore {
                            Text("Pending...")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if currentPhase == .metadataEnrichment {
                        ProgressView(value: Double(enrichmentProcessed), total: Double(max(1, enrichmentTotal)))
                            .tint(AppTheme.Colors.accent)

                        HStack {
                            Text("Enriched \(enrichmentProcessed) of \(enrichmentTotal) items")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((Double(enrichmentProcessed) / Double(max(1, enrichmentTotal))) * 100))%")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !enrichmentCurrentTitle.isEmpty {
                            Text("Currently enriching: \"\(enrichmentCurrentTitle)\"")
                                .font(AppTheme.Font.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(AppTheme.Spacing.large)
                .background(AppTheme.Colors.cardFill(for: colorScheme))
                .cornerRadius(AppTheme.Radius.medium)

                // Sleep notification badge
                HStack(spacing: AppTheme.Spacing.small) {
                    Image(systemName: "sun.max.fill")
                        .foregroundStyle(Color.semanticGold(for: colorScheme))
                    Text("Sleep mode is temporarily paused to ensure uninterrupted import.")
                        .font(AppTheme.Font.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, AppTheme.Spacing.small)
            }

            Spacer()
        }
    }

    // Step 5: Summary
    private var summaryView: some View {
        VStack(spacing: AppTheme.Spacing.large) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 50))
                .foregroundStyle(Color.semanticGreen(for: colorScheme))

            Text("Import & Enrichment Completed Successfully!")
                .font(AppTheme.Font.bodyBold)
                .foregroundStyle(.primary)

            if let info = progressInfo {
                HStack(spacing: AppTheme.Spacing.large) {
                    VStack(spacing: 2) {
                        Text("New Added")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                        Text("\(info.importedCount)")
                            .font(AppTheme.Font.title3)
                            .foregroundStyle(Color.semanticGreen(for: colorScheme))
                    }

                    Divider().frame(height: 30)

                    VStack(spacing: 2) {
                        Text("Merged")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                        Text("\(info.mergedCount)")
                            .font(AppTheme.Font.title3)
                            .foregroundStyle(Color.semanticGold(for: colorScheme))
                    }

                    Divider().frame(height: 30)

                    VStack(spacing: 2) {
                        Text("Skipped")
                            .font(AppTheme.Font.caption)
                            .foregroundStyle(.secondary)
                        Text("\(info.skippedCount)")
                            .font(AppTheme.Font.title3)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(AppTheme.Spacing.large)
                .background(AppTheme.Colors.cardFill(for: colorScheme))
                .cornerRadius(AppTheme.Radius.medium)
            }

            Spacer()
        }
    }

    // File Analysis
    private func analyzeFile(at url: URL) {
        guard url.startAccessingSecurityScopedResource() else {
            errorMessage = "Permission denied to access file."
            return
        }
        defer { url.stopAccessingSecurityScopedResource() }

        analysisTask?.cancel()
        backupSource = nil
        backupSummary = nil
        isAnalyzing = true
        errorMessage = nil

        // Map while security-scoped access is active. The detached validation and
        // restore then use the owned mapping, not the sandbox URL.
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            isAnalyzing = false
            errorMessage = "Failed to read backup file: \(error.localizedDescription)"
            return
        }

        let container = modelContext.container
        analysisTask = Task.detached(priority: .userInitiated) {
            do {
                let source = try LibraryBackupSource(data: data)
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<MediaItem>()
                descriptor.propertiesToFetch = [\.id, \.typeValue]
                let existingItems = (try? context.fetch(descriptor)) ?? []
                let existingKeys = Set(existingItems.map {
                    MediaItemData.importKey(id: $0.id, typeRawValue: $0.type?.rawValue ?? "")
                })
                let inspection = try source.inspect(existingKeys: existingKeys)

                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.backupSource = inspection.source
                    self.backupSummary = inspection.summary
                    self.existingMatchCount = inspection.existingMatchCount
                    self.newItemsCount = inspection.newItemsCount
                    self.isAnalyzing = false
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                        self.currentStep = .preview
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self.isAnalyzing = false
                    self.errorMessage = "Failed to parse backup JSON: \(error.localizedDescription)"
                }
            }
        }
    }

    // Start Import Task (Two-Phase Gated Workflow)
    private func startImportProcess() {
        guard let source = backupSource, let summary = backupSummary else { return }

        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
            currentStep = .progress
            currentPhase = .localRestore
        }

        // 1. Temporarily prevent system and in-app sleep
        let sleepID = SleepManager.shared.beginPreventingSleep(reason: "Library Import & Enrichment")
        self.sleepAssertionID = sleepID

        BackgroundTaskManager.shared.isImportActive = true
        BackgroundTaskManager.shared.activeTaskDescription = "Importing \(summary.itemCount) library items..."

        let container = modelContext.container
        let strategy = selectedStrategy

        importTask = Task.detached(priority: .userInitiated) {
            let importService = BackgroundDataService(modelContainer: container)

            // Phase 1: Local Database Restore (100% offline & fast)
            let idsToBackfill: [String]
            do {
                let (_, _, _, backfillIDs) = try await importService.importLibraryData(
                    source: source,
                    strategy: strategy,
                    triggerPostImportBackfill: false
                ) { progress in
                    Task { @MainActor in
                        self.progressInfo = progress
                    }
                }
                try await importService.importCollections(source: source)
                idsToBackfill = backfillIDs
            } catch {
                await MainActor.run {
                    if let sleepID = self.sleepAssertionID {
                        SleepManager.shared.endPreventingSleep(id: sleepID)
                        self.sleepAssertionID = nil
                    }
                    BackgroundTaskManager.shared.isImportActive = false
                    BackgroundTaskManager.shared.activeTaskDescription = nil
                    self.backupSource = nil
                    self.backupSummary = nil
                    if !Task.isCancelled {
                        self.errorMessage = "Failed to restore backup: \(error.localizedDescription)"
                        self.currentStep = .selectFile
                    }
                }
                return
            }

            guard !Task.isCancelled else {
                await MainActor.run {
                    if let sleepID = self.sleepAssertionID {
                        SleepManager.shared.endPreventingSleep(id: sleepID)
                        self.sleepAssertionID = nil
                    }
                    BackgroundTaskManager.shared.isImportActive = false
                    BackgroundTaskManager.shared.activeTaskDescription = nil
                    self.backupSource = nil
                    self.backupSummary = nil
                }
                return
            }

            // Phase 2: Metadata Enrichment (TMDB/TVMaze genres, cast, episodes, providers)
            await MainActor.run {
                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                    self.currentPhase = .metadataEnrichment
                    self.enrichmentTotal = idsToBackfill.count
                    self.enrichmentProcessed = 0
                }
                BackgroundTaskManager.shared.activeTaskDescription = "Enriching metadata for \(idsToBackfill.count) items..."
            }

            if !idsToBackfill.isEmpty {
                await BackgroundTaskManager.shared.backfillMissingLibraryMetadata(priorityIDs: idsToBackfill) { processed, total, currentTitle in
                    Task { @MainActor in
                        self.enrichmentProcessed = processed
                        self.enrichmentTotal = total
                        self.enrichmentCurrentTitle = currentTitle
                    }
                }
                await BackgroundTaskManager.shared.refreshMissingAirDates(cap: 50)
                await BackgroundTaskManager.shared.refreshStalePremiereBadges()
            }

            guard !Task.isCancelled else {
                await MainActor.run {
                    if let sleepID = self.sleepAssertionID {
                        SleepManager.shared.endPreventingSleep(id: sleepID)
                        self.sleepAssertionID = nil
                    }
                    BackgroundTaskManager.shared.isImportActive = false
                    BackgroundTaskManager.shared.activeTaskDescription = nil
                    self.backupSource = nil
                    self.backupSummary = nil
                }
                return
            }

            await MainActor.run {
                if let sleepID = self.sleepAssertionID {
                    SleepManager.shared.endPreventingSleep(id: sleepID)
                    self.sleepAssertionID = nil
                }
                BackgroundTaskManager.shared.isImportActive = false
                BackgroundTaskManager.shared.activeTaskDescription = nil
                self.backupSource = nil
                self.backupSummary = nil
                MediaStateService.shared.postMediaStateChanged()

                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                    self.currentStep = .summary
                }
            }
        }
    }

    private func cancelImport() {
        analysisTask?.cancel()
        importTask?.cancel()
        if let sleepID = sleepAssertionID {
            SleepManager.shared.endPreventingSleep(id: sleepID)
            sleepAssertionID = nil
        }
        BackgroundTaskManager.shared.isImportActive = false
        BackgroundTaskManager.shared.activeTaskDescription = nil
        backupSource = nil
        backupSummary = nil
        progressInfo = nil
        dismiss()
    }
}
