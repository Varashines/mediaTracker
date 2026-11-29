import SwiftData
import SwiftUI

private let insightsScrollName = "insightsScroll"

struct InsightsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.sleepManager) private var sleepManager

    @State private var stats: LibraryStats?
    @State private var isLoading = true
    @State private var isRefreshing = false
    @State private var errorMessage: String?
    @State private var statsTask: Task<Void, Never>?
    @State private var refreshGeneration = 0
    @State private var customPassportImage: NSImage? = nil
    @State private var showCustomShareMenu = false
    @State private var showPassportPreview = false
    @State private var isRenderingPassport = false
    var refreshID: Int = 0

    // @AppStorage gives proper observation without a UserDefaults read per body eval.
    @AppStorage(AppPreference.backgroundIntensity.rawValue) private var backgroundIntensity = 1.0

    private var backgroundTint: some View {
        LinearGradient(
            colors: [
                AppTheme.Colors.accent.opacity(colorScheme == .dark ? 0.05 * backgroundIntensity : 0.03 * backgroundIntensity),
                .clear
            ],
            startPoint: .top,
            endPoint: .center
        )
    }

    var body: some View {
        ZStack {
            AppTheme.Colors.background(for: colorScheme)
                .overlay(backgroundTint)
                .ignoresSafeArea()

            if isLoading {
                InsightsSkeletonView()
            } else if let stats = stats, stats.totalMovies + stats.totalTVShows == 0 {
                // Empty library — a zeroed dashboard would read as broken data.
                LibraryEmptyStateView(
                    title: "No stats yet",
                    icon: "chart.bar.xaxis",
                    description: "Track a few movies or shows and your taste insights will appear here.",
                    actionLabel: "Explore Discovery",
                    action: { NavigationRouter.shared.pendingCategory = .discover }
                )
            } else if let stats = stats {
                ScrollView {
                    LazyVStack(spacing: AppTheme.Spacing.xLarge) {
                        insightsIntroduction
                            .padding(.horizontal, AppTheme.Spacing.pageMargin)
                            .padding(.top, AppTheme.Spacing.xLarge)

                        // ── Cinema DNA card ───────────────────────────────
                        SpectrumView(items: stats.barcodeData)
                            .padding(.horizontal, AppTheme.Spacing.pageMargin)

                        // ── Overview ─────────────────────────────────────
                        InsightsSectionCard(title: "Overview", secondLine: "At a Glance") {
                            HeroStatPills(stats: stats)
                        }
                        .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        .padding(.top, AppTheme.Spacing.xLarge)

                        // ── Taste Profile ─────────────────────────────────
                        InsightsSectionCard(title: "Taste Profile", secondLine: "Signature") {
                            TasteProfileCard(stats: stats)
                        }
                        .padding(.horizontal, AppTheme.Spacing.pageMargin)
                        .padding(.top, AppTheme.Spacing.xLarge)

                        // ── Hall of Fame – full-bleed sections ────────────
                        if stats.topRatedActors.count > 1 || stats.topRatedCreators.count > 1 {
                            HallOfFameView(stats: stats)
                                .padding(.top, AppTheme.Spacing.xLarge)
                        }
                    }
                    .padding(.vertical, AppTheme.Spacing.xLarge)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .trackFastScrollingEnv()
            } else if let error = errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Could not load insights")
                        .font(.headline)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Retry") { refreshData(force: true) }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .saturation(showPassportPreview && !AppThemeCoordinator.isReducingVisualEffects ? 0.3 : 1)
        .blur(radius: showPassportPreview && !AppThemeCoordinator.isReducingVisualEffects ? 5 : 0)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: showPassportPreview)
        .toolbarMaterial(isSleeping: sleepManager.isAsleep)
        .onAppear(perform: { refreshData() })
        .onChange(of: refreshID) { _, _ in refreshData(force: true) }
        .onDisappear {
            statsTask?.cancel()
            statsTask = nil
        }
        .toolbar {
            InsightsToolbar(
                hasStats: stats != nil,
                isRefreshing: $isRefreshing,
                showPassportPreview: $showPassportPreview
            )
        }
        .overlay {
            if showPassportPreview, let stats {
                ZStack {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showPassportPreview = false } }
                        .transition(.opacity)

                    VStack(spacing: 16) {
                        HStack {
                            Text("CINEMA WRAPPED PASSPORT")
                                .font(.system(size: 11, weight: .black, design: .monospaced))
                                .kerning(1.5)
                                .foregroundStyle(.white.opacity(0.85))

                            Spacer()

                            Button {
                                AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showPassportPreview = false }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.white.opacity(0.4), .white.opacity(0.12))
                            }
                            .buttonStyle(.plain)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                            .padding(.vertical, -AppTheme.Spacing.medium)
                            .accessibilityLabel("Close")
                            .help("Close")
                        }

                        PassportCardView(stats: stats)
                            .scaleEffect(0.85)
                            .frame(width: 420 * 0.85, height: 630 * 0.85)
                            .environment(\.colorScheme, .dark)
                            .shadow(color: .black.opacity(0.45), radius: 24, y: 12)

                        Button {
                            if customPassportImage != nil {
                                AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                    showCustomShareMenu = true
                                }
                                return
                            }
                            guard !isRenderingPassport else { return }
                            isRenderingPassport = true
                            Task { @MainActor in
                                // Yield once so the button can paint its busy state
                                // before ImageRenderer does the 2× export.
                                await Task.yield()
                                let image = PassportCardView(stats: stats).renderToImage(scale: 2)
                                customPassportImage = image
                                isRenderingPassport = false
                                if image != nil {
                                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                                        showCustomShareMenu = true
                                    }
                                }
                            }
                        } label: {
                            Label(
                                isRenderingPassport ? "Rendering…" : "Share Passport",
                                systemImage: "square.and.arrow.up"
                            )
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(AppTheme.Colors.accent))
                        }
                        .buttonStyle(.plain)
                        .contentShape(Capsule())
                        .disabled(isRenderingPassport)
                        .shadow(color: AppTheme.Colors.accent.opacity(0.35), radius: 8, y: 4)
                    }
                    .padding(20)
                    .frame(width: 410)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .fill(Color(white: 0.08).opacity(0.95))
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.white.opacity(0.15), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.6), radius: 30, y: 15)
                    )

                    if showCustomShareMenu, let img = customPassportImage {
                        ZStack {
                            Color.black.opacity(0.4)
                                .ignoresSafeArea()
                                .onTapGesture { showCustomShareMenu = false }

                            CustomShareMenuView(
                                image: img,
                                title: "Cinema_Wrapped_Passport",
                                onDismiss: {
                                    showCustomShareMenu = false
                                    showPassportPreview = false
                                }
                            )
                        }
                        .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }
                }
                .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
        }
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: showPassportPreview)
        .animation(AppTheme.Animation.adaptive(AppTheme.Animation.springSnappy), value: showCustomShareMenu)
    }

    private var insightsIntroduction: some View {        VStack(alignment: .leading, spacing: AppTheme.Spacing.micro) {
            Text("YOUR LIBRARY, DISTILLED")
                .font(AppTheme.Font.caption)
                .kerning(AppTheme.Kerning.wide)
                .foregroundStyle(AppTheme.Colors.accent)

            Text("The patterns behind what you watch and what you love.")
                .font(AppTheme.Font.bodyMedium)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func refreshData(force: Bool = false) {
        if !force, statsTask != nil { return }

        statsTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let hadStats = stats != nil
        if !hadStats {
            // Remove the old error view and show the skeleton while a retry runs.
            errorMessage = nil
            isLoading = true
        }
        isRefreshing = hadStats
        let startedAt = Date()

        statsTask = Task {
            let actor = LibraryStatsActor(modelContainer: modelContext.container)
            do {
                let result = try await actor.fetchStats(includeCinephileData: true, force: force)
                guard !Task.isCancelled else { return }

                if !hadStats {
                    // A warm cache can return in a frame or two, which made the
                    // skeleton flash during the navigation push. Give the opening
                    // transition a minimum beat before swapping in content.
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let remaining = max(0, 0.35 - elapsed)
                    if remaining > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    }
                    guard !Task.isCancelled else { return }
                }

                await MainActor.run {
                    guard self.refreshGeneration == generation else { return }
                    AppTheme.Animation.with(AppTheme.Animation.easeInOut) {
                        if self.stats != result {
                            self.stats = result
                            self.customPassportImage = nil
                        }
                        self.isLoading = false
                        self.isRefreshing = false
                        self.errorMessage = nil
                    }
                    self.statsTask = nil
                }
            } catch {
                if !(error is CancellationError) {
                    AppLogger.debug("Error fetching stats: \(error)")
                    await MainActor.run {
                        guard self.refreshGeneration == generation else { return }
                        if hadStats {
                            AppErrorState.shared.showToast(
                                "Couldn't refresh insights",
                                style: .warning
                            )
                            self.errorMessage = nil
                        } else {
                            self.errorMessage = "Something went wrong while loading your insights. Try Database Repair in Settings > Data, then retry."
                        }
                        self.isLoading = false
                        self.isRefreshing = false
                        self.statsTask = nil
                    }
                }
            }
        }
    }
}

private struct InsightsToolbar: ToolbarContent {
    let hasStats: Bool
    @Binding var isRefreshing: Bool
    @Binding var showPassportPreview: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if hasStats {
                Button {
                    guard !isRefreshing else { return }
                    AppTheme.Animation.with(AppTheme.Animation.springSnappy) { showPassportPreview = true }
                } label: {
                    if isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .help("Share Cinema Wrapped Passport (⌘S)")
                .accessibilityLabel("Share Cinema Wrapped Passport")
            }
        }
    }
}
