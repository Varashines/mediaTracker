# MediaTracker

Native macOS media tracking app (SwiftUI + SwiftData). Targets macOS 15+, Swift 6.0 strict concurrency.

## Documentation map

- `ARCHITECTURE.md` — current shape at the top; everything below the
  "Historical architecture" divider is v6-era and **not** current.
- `AUDIT-2026-12-12.md` — the current full audit: feature inventory, verified
  defects, doc drift, and the P0–P4 work plan. Start here for "what is wrong".
- `DOCUMENTATION.md` — current technical guide (rewritten 2026-12-12).
- `ROADMAP.md` — what shipped and what is next.
- `AUDIT-2026-10-25.md` — historical audit; superseded, kept for context.
- `PLAN-ScrollPerformance.md` — parked scroll-performance deep dive (mostly landed).

When a document disagrees with `Sources/`, the code wins. Update the document.

## Build & Test

```bash
swift build                          # debug build
swift build -c release               # release build
swift test                           # run all tests (XCTest)
swift test --filter <TestCase>       # run single test class
swift test --filter "BadgeEngineTests|DetailViewModelTests"  # run multiple test classes
```

**Note**: `DiscoverySyncServiceTests/testNetworkCountDeduplication` previously made **real network calls** (via `extractMissingColors`); it is now stubbed with `MockURLProtocol` (through `ImageCache.configureForTesting`) and is deterministic/fast in isolation. The SwiftData teardown crash that used to break full-suite runs — a deferred `Task { @MainActor in … }` outliving a deallocated `ModelContainer` — is now **fixed at the root**: `MediaItem`'s `state` and `taste` setters capture `modelContext?.container` and hold it for the task's lifetime, so the store outlives the work that touches it. Note `guard modelContext != nil` does *not* detect a dead container. If the suite crashes this way again, look for a new deferred task that was not given the same treatment.

### GitHub workflows
- `.github/workflows/release.yml` — triggers on `v*` tags; builds both-arch DMGs **and creates a public GitHub Release**.
- `.github/workflows/build-only.yml` — manual `workflow_dispatch`; builds both-arch DMGs and uploads them as **artifacts only** (no release). Version is a workflow input.
- `.github/workflows/ci.yml` — the `build-and-test` gate. Required on `main`, so a release PR must be green before it merges.

### Release process
`develop` is the integration branch; `main` is the release branch. Releases go through a PR so every release has an auditable checkpoint with CI and approval on the release itself.

```bash
# 1. feature work
git switch develop && git pull
git switch -c feature/my-change        # branch off develop
# ... make changes, commit per phase ...
git push -u origin feature/my-change

# 2. verify with a real both-arch build before merging
gh workflow run build-only.yml --ref feature/my-change -f version=9.6.4
gh run watch <run-id> --exit-status

# 3. merge to develop
gh pr create --base develop --head feature/my-change
gh pr merge <n> --squash

# 4. bump the version (only when planning a release)
#    MARKETING_VERSION in project.yml, both targets, on its own branch -> PR -> develop

# 5. release: a release/X.Y.Z branch off main whose tree matches develop, then tag
#    (a direct develop -> main PR shows as conflicting: every release squash on
#    main mints twin commits, so git has no shared history left to diff against)
git switch -c release/10.7.4 origin/main
git read-tree -u --reset develop       # tree becomes exactly develop's
git commit -m "Release 10.7.4"
git push -u origin release/10.7.4
gh pr create --base main --head release/10.7.4
gh pr merge <n> --squash               # squash or rebase; NOT a merge commit (see below)
git switch main && git pull
git tag -a v10.7.4 -m "Release v10.7.4: …" && git push origin v10.7.4
```

**Notes:**
- `main` has `required_linear_history` enabled, so a release PR **must** be squashed or rebased. A merge commit will be rejected.
- The release tag fires `.github/workflows/release.yml`, which publishes the GitHub Release and both DMGs.
- `main...develop` normally reads `0  <n>` with a non-zero count. That is **expected**: each release PR mints new commits on `main`, so the same change exists under two hashes (the squash twin on `main`, the original on `develop`). The trees are identical and nothing is stranded. It is cosmetic — do not force-push either branch to chase a `0  0`.
- Because of that, cherry-picking between branches needs the PR number rather than the raw SHA.
- Do not merge `main` back into `develop`. A merge commit in `develop` is what makes *"This branch can't be rebased"* appear on later PRs.

**Health check:**

```bash
git rev-list --left-right --count origin/main...origin/develop   # expect "0  <n>"
git diff --stat origin/main origin/develop                        # should be empty when nothing is pending
```

## Architecture

Single executable target, no packages/dependencies. All code in `Sources/MediaTracker/`.

### Key entrypoints
- `App.swift` — scene setup, model container, theme application, biometric app-lock gate, deferred startup
- `ContentView.swift` — `LibraryDetailView` with `NavigationStack`, sidebar routing, filter/pagination
- `MediaViewModel.swift` — central state: navigation, filters, displayed items, discovery caches

### Data layer
- `MediaItem.swift` — core `@Model` with 40+ properties, `syncCachedProperties()` for cache invalidation
- `MediaFilterActor.swift` — filtering/sorting (split into `MediaSorting.swift`, `MediaGrouping.swift`, `HomeCategoryProcessor.swift`)
- `BackgroundDataService.swift` + `BackgroundDataService+Refresh.swift` — API sync, metadata refresh, per-season cast
- `SeasonCastMember.swift` — per-season aggregate cast (`/tv/{id}/season/{n}/aggregate_credits`), linked to `TVSeason`
- `TasteMath.swift` — central taste math: title-weight tiers, season weights, effective-season-taste rule
- `AppLockService.swift` — biometric (Touch ID) app lock, lock on launch/inactive
- `SaveCoordinator.swift` — debounced saves. **Never call `context.save()` in hot paths**
- `MediaStateService.swift` — change broadcasting via count-based invalidation
- `WatchHistoryCoordinator.swift` / `WatchActivityResolver.swift` — the watch ledger: cycles, events, voiding, rewatches, watch dates
- `CloudSyncService.swift` — optional Supabase sync; tracking state only, last-writer-wins (split by concern into `+Impact`, `+Rows`, `+Push`, `+Apply`, `+Transport`; one actor)
- `LibraryImportExport.swift` / `LibraryImportService.swift` — JSON backup export, streaming restore, import strategies
- `FacetIndexActor.swift` — normalized genre/provider/network index used to narrow SQL queries
- `MediaFilterPredicates.swift` / `MediaSorting.swift` / `MediaGrouping.swift` — query engine pieces
- `StoreLocation.swift` / `App/StoreFactory.swift` — store paths, migration failure recovery, backup restore

### View layer
- Views are `<Feature>View.swift` structs, prefixed by domain
- View models use `@Observable @MainActor` (not `ObservableObject`)
- Design system in `AppTheme.swift` — **always use AppTheme constants**, never hardcode values
- `Scripts/design-token-audit.sh` counts raw paddings/radii/font sizes that bypass the tokens. CI enforces a budget (`Scripts/design-token-budget.txt`) that may only go down; lower it as phases clean up.

## Critical Conventions

### SwiftData
- **Always guard** `item.modelContext != nil` before any model operation
- Use `#Predicate` for type-safe queries (raw strings only in `#Predicate` contexts)
- Use `MediaItem.thumbnailProperties` for `propertiesToFetch`
- Use `item.commitChange()` for sync+save+broadcast (replaces 3-line boilerplate)
- Enums stored as raw strings: use `MediaState.activeRaw` etc. in `#Predicate`

### Animations — avoid jitter
- **Never** call `dismiss()` inside `withAnimation` that changes view content
- Close overlays first, then dismiss after delay (`DispatchQueue.main.asyncAfter(deadline: .now() + 0.25)`)
- Defer `MediaStateService.postMediaStateChanged()` until after dismiss animation completes
- Use `AppTheme.Animation.springGentle` or `.springSnappy`
- **Progressive content**: heavy screens show a `.shimmering()` skeleton while loading. Do **not** add an artificial sleep before rendering — `InsightsView` deliberately renders as soon as the (cached or computed) stats are ready.

### Credentials
- API keys and the Supabase sync key live in an **encrypted vault**, never `@AppStorage`/`UserDefaults`. `Secrets` (`Services/Secrets.swift`) writes `Application Support/<app>/credentials.vault` (AES-GCM) and keeps only a 32-byte master key in the Keychain. Add new secrets to `SecretKey` so the defaults migration, the legacy-Keychain import and the settings reset pick them up.
- Read with `Secrets.value(for: .tmdb)`; write with `Secrets.set(_:for:)`. Do not add `SecAccessControl` — the master key item must stay prompt-free.
- The vault is ciphertext at rest; **the Keychain master key is the gate**, so backup/restore and the `install.sh` signing rules below still apply. There is exactly one item to approve, not one per credential.
- Failure handling is deliberate: an unreadable envelope is quarantined (`credentials.vault.corrupt-*`), never overwritten, and a missing/refused master key leaves the file untouched so restoring the item makes it readable again. `CredentialVault` takes an injected key provider, which is how tests exercise it without the Keychain.
- Silence depends on code signing: `install.sh` signs with the local identity from `Dev/setup-signing.sh`. Ad-hoc signing (`--sign -`) changes the app's designated requirement every build, so macOS re-asks for Keychain access. If a user reports repeated prompts, check which identity the build used.
- Outside the app bundle (`swift test`), `Secrets` transparently falls back to `UserDefaults`, so tests seed keys exactly as before.

### Theming
- Accent colors via `AppTheme.Colors.accent` (reads dynamically from `AppThemeCoordinator.shared.accent`)
- Backgrounds via `AppTheme.Colors.background(for: colorScheme)` (delegated to `AppThemeCoordinator.shared.background`)
- Card fills via `AppTheme.Colors.cardFill(for: colorScheme)` (delegated to `AppThemeCoordinator.shared.cardFill`)
- DetailView uses `AppTheme.Colors.background(for: colorScheme)` — integrates custom theme backgrounds with vibrant poster overlays
- DiscoveryCard uses network's own theme color, not the global accent
- **Custom Palettes**: six presets, resolved and propagated dynamically via the `@Observable AppThemeCoordinator`: Mac (0, true system accent), Trippy (1), Chill (2), Epic (3), Emotional (4), Sunset (5). Apply these to views using the `.adaptiveBackground()` modifier. `AppThemeCoordinator.presets` is the source of truth; there is no Earth/Forest/Ocean/Dusk/Midnight palette.
- **Layout Squeezing Constraint**: In Settings panels, avoid horizontal layouts (side-by-side labels and wide pickers) that cause label text to wrap/clipping. Stack forms vertically (labels above pickers) to prevent truncation.
- **Theme Transition Delay Bug**: SwiftUI on macOS has a known issue where dynamically transitioning `.preferredColorScheme` from a concrete value (`.light`/`.dark`) to `nil` (to follow the system) fails to immediately update the environment's `\.colorScheme`.
  - *Solution*: In `App.swift`, we subscribe to system appearance changes via `NSApp.publisher(for: \.effectiveAppearance)`. When the theme preference is set to System/Auto (`0`), we compute and return the concrete `systemColorScheme` (either `.dark` or `.light`) rather than `nil`. This forces SwiftUI to immediately redraw the view hierarchy without any lag.
- **Reactive Theme & Palette Updates**: Static color queries normally do not register SwiftUI layout dependencies.
  - *Solution*: `AppTheme.Colors` properties read from the `@Observable @MainActor class AppThemeCoordinator`, which observes `UserDefaults.didChangeNotification`. When preference changes are detected, the coordinator updates its reactive properties, instantly forcing SwiftUI to redraw any view referencing these color tokens.

### Button Hit-Testing
- **`.buttonStyle(.plain)` strips hit targets** — buttons only respond to taps on their label content, not the padded area. Always add `.contentShape(Capsule())` or `.contentShape(Rectangle())` after padding/background on button labels. This affects ~40 buttons across the app.

### SVG Logo Support
- `ImageCache.swift` uses `NSImage(data:)` to render SVGs (macOS 14+ private API `_NSSVGImageRep`). When `CGImageSource` fails for SVG data, it falls back to `renderSVGToCGImage` via NSImage.
- `Networking.swift` sorts SVGs first in `processLogoURLs()` and fetches at `w780` resolution for crisp display.
- `TitleSection.swift` displays logos at `CGSize(width: 780, height: 185)` — matched to source resolution to avoid upscale blur.

### Navigation Transitions
- **`matchedGeometryEffect` does NOT work with NavigationStack push/pop on macOS** — the source view is not preserved during the push animation. The only official solution is `.navigationTransition(.zoom(...))` which is iOS-only.
- The hero poster transition from grid to detail view currently uses the default NavigationStack slide. The `matchedGeometryEffect` on poster views is wired but inactive for push — it only animates during pop.

### Keyboard Shortcuts & Interactions
- **Contextual Shortcuts**: The spacebar shortcut (`.keyboardShortcut(.space, modifiers: [])`) in the detail view is contextual:
  - TV Shows: Marks the next unwatched episode as seen via `viewModel.markNextEpisodeWatched()` and triggers haptic `.markWatched`.
  - Movies: Toggles overall completion via `viewModel.toggleWatched()` and triggers haptic `.markWatched` / `.stateChange`.
- **Status Cycling**: Use the `w` shortcut to cycle state (`viewModel.cycleStatus()`) with haptic responses.
- **Back Shortcut** (`Cmd + Left`): Global handler in `ContentView` pops a pushed detail first, then exits the current collection (`selectedCollectionID = nil`). `FilteredLibraryGridView` has its own local Cmd+Left that pops the filtered grid.

### Time constants
- Use `TimeInterval.days7`, `.days30`, `.secondsInDay` — never raw `86400`

### Reusable components
- `HoverScaleEffect()` — hover with scale + shadow
- `GlassCard` — material fill + stroke container
- `CardHoverChrome` — shared card chrome; `suppressEffects` drops stroke/shadow during fast scroll
- `SmartBadgeView` / `StatusBadgePrimitive` — smart badge + progress ring; the closest thing to a "pill badge"
- `HoverMetadataPills` / `HoverPill` — hover-only title/year/episode capsules
- `SectionHeader` — icon + title + optional subtitle and isolated scroll-progress bar
- `skeletonPulse()` / `shimmering()` — loading treatments, both disabled under Reduce Effects
- `safeSave(context)` — error-handled save in MainActor context

### Known limitations (see `AUDIT-2026-12-12.md`)
- `MediaStateService` broadcasts a **single** `lastChangedItemID`; two changes in one run-loop turn can drop one ID.
- `TVEpisode.showID` was never indexed by SwiftData (lightweight migration does
  not add indexes); `StoreIndexRepair` now creates `(showID, isWatched)` at launch.
  Per-show queries can rely on it, but still avoid fetching the whole show set.
- JSON backups are format v2 and include the watch ledger. `.skip`/`.merge` leave
  existing ledger rows untouched; `.overwrite` replaces matching cycle/event fields.
  Restoring skips history for titles absent locally and drops events whose cycle is missing.
- `MediaCollection.id` cannot declare a staged SwiftData unique constraint while
  all schema versions share one model class. A launch-time unique index enforces
  it instead, installed after the idempotent `deduplicateCollectionsIfNeeded`
  repair clears legacy duplicates; sync also resolves duplicate UUIDs deterministically.
- `DateUtils.sameWeek` deliberately ignores same-year dates: it powers the
  "This Week in History" surface, which resurfaces titles released this week in
  previous years. Change the label and the logic together, never one alone.
