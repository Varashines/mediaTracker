import SwiftUI
import SwiftData

struct DataSection: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var scheme
    @State private var showClearConfirmation = false
    @State private var exportData: Data?
    @State private var showExportDialog = false
    @State private var showImportSheet = false
    @State private var backupCount = 0
    @State private var lastBackupDate: Date?

    private static let backupDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var backupSubtitle: String {
        if backupCount == 0 {
            return "No automatic backups yet"
        }
        if let date = lastBackupDate {
            return "\(backupCount) backups · Last: \(Self.backupDateFormatter.string(from: date))"
        }
        return "\(backupCount) backups stored"
    }

    private var dateRepairSubtitle: String {
        if backgroundManager.isRepairingMissingDates {
            return "Checking titles for missing or stale dates…"
        }
        if let summary = backgroundManager.lastDateRepairSummary {
            return summary
        }
        return "Repair missing or stale release and episode dates"
    }

    private var backgroundManager: BackgroundTaskManager {
        BackgroundTaskManager.shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
            SettingsCard(color: .blue) {
                VStack(spacing: 0) {
                    SettingsRow(title: "Export Library", subtitle: "Save a JSON backup of your collection", showDivider: true) {
                        SettingsButton(title: "Export") {
                            let container = modelContext.container
                            Task.detached(priority: .utility) {
                                do {
                                    let context = ModelContext(container)
                                    let descriptor = FetchDescriptor<MediaItem>(sortBy: [SortDescriptor(\.title)])
                                    let items = try context.fetch(descriptor)
                                    let backup = LibraryBackupBuilder.build(items: items, context: context)
                                    let exportData = try LibraryBackupBuilder.encodeArchive(backup)
                                    await MainActor.run {
                                        self.exportData = exportData
                                        self.showExportDialog = true
                                    }
                                } catch {
                                    await MainActor.run {
                                        AppErrorState.shared.surfaceError("Export failed: \(error.localizedDescription)")
                                    }
                                }
                            }
                        }
                    }
                    SettingsRow(title: "Import Library", subtitle: "Restore from a MediaTracker backup file", showDivider: true) {
                        SettingsButton(title: "Import Wizard...") {
                            showImportSheet = true
                        }
                    }
                    SettingsRow(title: "Back Up Now", subtitle: "Create a backup immediately", showDivider: true) {
                        SettingsButton(title: "Back Up") {
                            Task {
                                await backgroundManager.backupNow()
                                let info = LibraryImportExportService.autoBackupInfo()
                                await MainActor.run {
                                    backupCount = info.count
                                    lastBackupDate = info.lastDate
                                }
                            }
                        }
                    }
                    SettingsRow(title: "Auto Backups", subtitle: backupSubtitle, showDivider: false) {
                        SettingsButton(title: "Show in Finder") {
                            let url = (try? StoreLocation.autoBackupDirectory()) ?? URL.applicationSupportDirectory.appendingPathComponent("AutoBackups")
                            if !FileManager.default.fileExists(atPath: url.path) {
                                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                            }
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
                        }
                    }
                }
            }

            SettingsCard(color: .teal) {
                VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Background Task Queue")
                                .font(AppTheme.Font.bodyMedium)
                                .foregroundStyle(.primary)
                            if let activeTask = backgroundManager.activeTaskDescription {
                                Text(activeTask)
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(AppTheme.Colors.accent)
                            } else {
                                Text("All background tasks idle")
                                    .font(AppTheme.Font.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if backgroundManager.isImportActive || backgroundManager.isRepairingMissingDates {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .padding(AppTheme.Spacing.medium)
            }

            SettingsCard(color: .orange) {
                VStack(spacing: 0) {
                    SettingsRow(title: "Database Repair", subtitle: "Fix relationships and remove duplicates", showDivider: true) {
                        if DataService.shared.isRunningMaintenance {
                            ProgressView()
                                .controlSize(.small)
                                .help("Repair in progress…")
                        } else {
                            SettingsButton(title: "Repair") {
                                DataService.shared.runMaintenance(modelContext: modelContext)
                            }
                        }
                    }
                    SettingsRow(title: "Date Repair", subtitle: dateRepairSubtitle, showDivider: true) {
                        if backgroundManager.isRepairingMissingDates {
                            ProgressView()
                                .controlSize(.small)
                                .help("Date repair in progress…")
                        } else {
                            SettingsButton(title: "Repair Dates") {
                                Task {
                                    await backgroundManager.repairMissingDates(force: true, cap: 50)
                                }
                            }
                        }
                    }
                    SettingsRow(title: "Image Cache", subtitle: "Clear downloaded poster images", showDivider: false) {
                        SettingsButton(title: "Purge") {
                            ImageCache.shared.clearFullCache()
                            AppErrorState.shared.showToast("Image cache cleared.", style: .success)
                        }
                    }
                }
            }

            GroupContainer(isDangerZone: true) {
                SettingsRow(title: "Delete All Data", subtitle: "Permanently wipe your entire library", showDivider: false) {
                    SettingsButton(title: "Delete", color: .red) {
                        showClearConfirmation = true
                    }
                }
            }
        }
        .sheet(isPresented: $showImportSheet) {
            ImportWizardSheet()
        }
        .onAppear {
            let info = LibraryImportExportService.autoBackupInfo()
            backupCount = info.count
            lastBackupDate = info.lastDate
        }
        .confirmationDialog("Delete Everything?", isPresented: $showClearConfirmation) {
            Button("Delete All Library Data", role: .destructive) {
                DataService.shared.clearDatabase(modelContext: modelContext)
            }
        } message: {
            Text("Permanently deletes every item, collection, and cached image. This cannot be undone — export a backup first if you might want your data later.")
        }
        .fileExporter(isPresented: $showExportDialog, document: exportData.map { JSONFileDocument(data: $0) }, contentType: .mediaTrackerBackup, defaultFilename: "MediaTracker_Backup.mtbackup") { result in
            if case .failure(let error) = result {
                AppErrorState.shared.surfaceError("Export failed: \(error.localizedDescription)")
            }
            exportData = nil
        }
    }
}
