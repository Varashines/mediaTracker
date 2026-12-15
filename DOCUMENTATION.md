# MediaTracker — Technical Documentation

> **Status: current.** Updated 2026-12-15 against `develop` at 10.7.3.
> The previous version described a v6-era app and was roughly 2× out of date.
>
> For defects, the feature inventory and the work plan, read
> [`AUDIT-2026-12-12.md`](AUDIT-2026-12-12.md). For contributor conventions read
> [`AGENTS.md`](AGENTS.md). Everything in `ARCHITECTURE.md` below the historical
> divider is v6-era and is not current.

---

## 1. What the app is

A native macOS app (SwiftUI + SwiftData) for tracking movies and TV: your library,
watch progress, rewatches, taste ratings, air dates, recommendations, collections
and statistics. Offline-first; an optional self-hosted Supabase backend syncs
tracking state to a companion Android app.

- macOS 15.0+, Swift 6 strict concurrency, universal binary.
- One executable target, **zero SwiftPM dependencies**.
- Bundle identifiers: `com.vara.mediatracker` (release), `com.vara.mediatracker.dev`.
- Metadata from TMDB, optional OMDb ratings, TVMaze airstamps, optional MooreMetrics
  recommendations.

---

## 2. Build, run, release

A full **Xcode** install is required — Command Line Tools alone cannot expand the
SwiftData `@Model` macro.

```bash
swift build                 # debug
swift build -c release      # release
swift test                  # full suite
bash install.sh             # build .app and install to /Applications
bash install.sh --debug-app # debug binary packaged as a real .app
```

`install.sh` resolves the toolchain (Xcode-beta first), reads `MARKETING_VERSION`
from `project.yml` so the bundle can't drift, and signs with the local identity from
`Dev/setup-signing.sh`.

Release flow: `develop` → PR → `main` (squash only; `required_linear_history`),
then a `v*` tag triggers `release.yml`, which builds both architectures, signs with
the self-signed identity when `CERT_P12_BASE64` is present (ad-hoc with a warning
otherwise), and publishes DMGs. Notarization is deliberately not attempted.
`build-only.yml` produces artifacts for a branch without releasing. `ci.yml` runs a
build and the **full** test suite as the merge gate.

---

## 3. Architecture

```
Views → ViewModels → Services → Models
App owns composition, store startup and lifecycle
```

- **Views** render and own local visual state.
- **ViewModels** (`MediaViewModel`, `DisplayCache`, `FilterState`, `PaginationState`,
  `CollectionState`, `DiscoveryCache`) own presentation state and task lifetime.
- **Services** own domain operations and infrastructure.
- **Models** own persistence and invariants.

Shared code must not depend on a feature; persistence adapters sit at the shared
edge. Mutations that must stay consistent across screens go through
`TrackingCommands`, `LibraryCommands`, `EpisodeCatalogService` or
`WatchHistoryCoordinator` rather than being written inline in a view.

Entry points:

| File | Role |
|---|---|
| `App.swift` | scenes, container, theme, app lock, deferred startup |
| `Features/Library/Views/ContentView.swift` | split view, sidebar routing, refresh orchestration |
| `ViewModels/MediaViewModel.swift` | filters, pagination, display and discovery state |
| `Features/Library/Coordinators/LibraryRefreshCoordinator.swift` | update / load-more / load-previous tasks |
| `Services/StoreFactory.swift` | container construction and migration-failure recovery |

---

## 4. Concurrency

- UI state is `@Observable` on `@MainActor`.
- Heavy work runs in `@ModelActor`s (17 of them) with their own `ModelContext`.
- Values cross actor boundaries as `PersistentIdentifier` or Sendable snapshots
  (`MediaThumbnailMetadata`, `PaginatedResult`, `SimpleCastMember`) — never as models.
- Main-context autosave is **disabled**. `SaveCoordinator` is the only save path:
  350 ms debounce, `forceSave` for destructive work, `flushAll` on background and
  `willTerminate`.
- `MediaStateService` broadcasts counters (`needsFullRefreshCount`,
  `needsSingleItemUpdateCount`, taste/discovery/recommendation counters) with a
  120 ms full-refresh debounce and a 500 ms derived-cache invalidation debounce.
  Views observe only the counter they need through `MediaStateLeafObserver`.
- Startup is deferred 2.5 s so the first frame renders before background tasks,
  facet-index rebuild, search-text backfill and notification scheduling begin.
- `SleepManager` marks the app idle after 60 s, prioritises background work, and
  holds reference-counted sleep assertions.

---

## 5. Data model

19 `@Model` entities. Full detail is in the audit; the shape:

| Group | Entities |
|---|---|
| Library | `MediaItem`, `MovieDetails`, `TVShowDetails`, `TVSeason`, `TVEpisode` |
| Credits | `CastMember`, `SeasonCastMember` |
| Organisation | `MediaCollection`, `MediaFacetIndex` |
| Discovery | `NetworkEntity`, `GenreEntity`, `LanguageEntity`, `BadgeEntity`, `ProviderEntity`, `StudioAliasEntity` |
| Caches | `SearchCacheEntity`, `PersonImageEntity` |
| Ledger | `WatchCycle`, `WatchEvent` |

**Identifiers.** `MediaItem.id = "{movie|tv}_{tmdbID}"` is unique. Episodes are
canonically `tv_{show}_s{season}_e{episode}`; the legacy `{show}_{s}_{e}` form is
accepted and normalised by `EpisodeIdentifier`.

**Denormalization.** `MediaItem` stores ~25 derived fields (genres, network,
providers, runtimes, counts, progress, badge, `searchableText`, `storedCast`) so
filters, sorts and cards never fault relationships. Every mutation path must satisfy
`syncCachedProperties(dirty:)`, `recalculateCachedProperties` and
`applyWatchedState`. Property-subset lists (`thumbnailProperties`,
`refinementProperties`, `searchRefinementProperties`, `homeCandidateProperties`,
`smartRuleProperties`) bound fetch I/O — a new derived field must be added to the
right list.

**Watch ledger.** `WatchCycle` is one viewing pass (a show can have several open
cycles by design). `WatchEvent` is an immutable occurrence; un-watching **voids** an
event instead of deleting it so the void can sync. `firstWatchedDate` is durable;
`watchedDate` / `lastWatchedDate` are the disposable projection. Rewatch entry is
manual-only, and an untouched 0 % rewatch is auto-abandoned.

**Migrations.** `SchemaV1` + `SchemaV2` with a lightweight `MediaTrackerMigrationPlan`
stage. Separately, 20+ one-shot data migrations in `DatabaseMigrations` are gated by
`UserDefaults` flags; fetches use checked errors and a failed read or save leaves the
flag unset so the next launch retries. `MediaCollection.id` uniqueness is enforced by
a launch-time unique index created after the idempotent duplicate-collection repair.
SQLite maintenance prunes use a busy timeout, explicit transactions and checked
results, and only set their done flags after a successful commit. Store-open failures
copy the store with WAL/SHM, validate the copy before deleting anything, and fall back
to a fresh store with a user-visible flag.

---

## 6. Query engine

`MediaFilterActor.filterAndSort` is the single read path:

1. Tokenise search and build a full filter-identity cache key.
2. Home short-circuits to `HomeCategoryProcessor`.
3. Grouped loads reuse a cached finished payload (display metadata + buckets)
   keyed by that identity and the library version; a grouped Load More slices
   the cached order and returns no groups.
4. Ungrouped page loads reuse a cached refined ID order (page-only fast path).
5. Collection overrides, then facet-index candidates for genre/network/provider
   when the candidate set is ≤500.
6. SQL predicate pushdown for category, search text, state, badge, language.
7. A complete 500-row batched drain only when Swift-side refinement is required
   (network, genre, language, year, provider, smart rules, search).
8. Refined-order, grouped-payload and SQL-count caches, two LRU slots each, keyed
   by library version.
9. Convert the returned rows to display metadata once; the page projection is
   already hydrated.

Caps: refinement batch 500; facet candidate limit 500; stats/calendar/metadata/
smart-collection scans 2,000; page 50; retained window 250.

Sorting and grouping live in `MediaSorting` / `MediaGrouping`; the in-memory
category parity rules in `MediaCategoryMatcher` must match `MediaFilterPredicates`.

---

## 7. Image pipeline

- NSCache keyed `url_widthxheight`; RAM-tiered (≥16 GB: 1,500 items / 256 MB;
  below: 400 / 64 MB).
- Decoding downsamples at `maxDimension × backingScaleFactor`; SVGs render through
  `NSImage`.
- Single-flight per cache key; 24 in-flight requests, 6 concurrent decodes; failed
  HTTP responses are not cached.
- Prewarming is session-scoped (`.libraryViewport`, `.libraryPagination`,
  `.recommendations`, `.detail`) so a load-more can't cancel first-page warming.
- Memory-pressure events clear the cache; `CachedImage` seeds synchronously from
  memory and drops artwork while asleep.

---

## 8. Taste, recommendations and stats

- **Affinity**: Bayesian `(loved + 0.5·liked − 0.5·disliked + 2.5) / (rated + 5)`;
  creator affinity adds a volume term; title weight by season count (1–2 = 1,
  3–6 = 2, 7+ = 3).
- **Effective season taste**: explicit override wins; otherwise the show's taste
  inherits only when the season is fully watched (`TasteMath`).
- **Per-season cast affinity** from `SeasonCastMember`, with a "counts a season"
  floor and a top-billed fallback.
- **Recommendations**: weighted genre/creator/cast/network/language fit, three
  synergy bonuses, asymmetric time decay, top 10, persisted with the taste version.
- **Stats**: `LibraryStatsActor` (1 h cache, memory → JSON → compute, 500-row
  batches) and `ScopedStatsActor` (24-entry LRU per filter). Genre DNA requires ≥10
  titles and ≥5 rated.

---

## 9. Cloud sync (optional)

Tracking state sync: media state/taste/soft-delete, custom poster URL (including a
deliberate reset), extracted theme palette, `date_added`, episode watch state,
collections + membership, and the watch cycle/event ledger. Titles, cast, the
episode catalog, `firstWatchedAt`, rewatch counts and derived caches are rebuilt
locally from TMDB. The impact calculation and selective pull compare the same
mergeable fields, so artwork-only, palette-only and date-only changes are listed
for review too.

| Data | Conflict rule |
|---|---|
| Media | Last user edit wins, clamped remote timestamps; palette adopted, `date_added` moves older |
| Episodes | Newest watch date; unwatch wins |
| Collections | `updatedAt` vs remote, tombstone deletion |
| Membership | Desired-set upsert + tombstones |
| Cycles | Only completion moves |
| Events | Union by UUID; void is forward-only |

Watermarks are `updated_at` cursors with a 5 s backoff; the checkpoint is only
advanced after a successful save and never when a row failed to decode. Deletes are
soft (one-day undo window) then purged locally; purge voids ledger rows and archives
cycles before the orphans are drained after sync. Pulled media state changes
recompute the cached smart badge.

The service is one actor split by concern: `CloudSyncService.swift` (orchestration),
`+Impact` (dry-run diff), `+Rows` (wire schemas), `+Push`, `+Apply` (reconcile) and
`+Transport` (PostgREST paging, watermarks, `SyncTimestamps`).

---

## 10. Backups and import/export

- JSON export (format v2): items, collections, watched episode IDs and dates,
  season taste overrides, scalar metadata, and the watch cycle/event ledger.
  Format v1 (without the ledger) still imports.
- Restore streams the file, validates all of it before writing, and supports
  `.skip` / `.merge` / `.overwrite`. Ledger restoration skips history for titles
  absent locally and drops events whose cycle is missing; `.overwrite` replaces
  matching cycle fields (including clearing a scope) and event fields (including
  `voidedAt`).
- Automated backups every 7 days in `AutoBackups/`, newest 5 kept.
- Retention elsewhere: 3 recovery backups, 3 pre-change store copies, 2 legacy root
  copies.

---

## 11. Design system

- All tokens in `AppTheme`: spacing 4–40, radii 4–28, ~24 type tiers, three shadow
  presets, 20+ named animations.
- Six palettes: Mac, Trippy, Chill, Epic, Emotional, Sunset.
- Theming pipeline: per-title CIELAB k-means palette → per-network logo colour →
  category mood colour → detail radial blooms, all observed through
  `AppThemeCoordinator`.
- One accessibility gate (`isReducingVisualEffects`) covers the in-app toggle, macOS
  Reduce Motion and Reduce Transparency; opacity-only crossfades intentionally
  bypass it.
- Shared components: `GlassCard`, `HoverScaleEffect`, `CardHoverChrome`,
  `MediaThumbnailView`, `ScrollingHStack`, `StaggerModifier`, `PosterView`,
  `CachedImage`, `SmartBadgeView`, `SectionHeader`, `ModularSection`, `FlowLayout`,
  `AnimatedCarousel`, `InteractiveButtonStyle`, `LibraryBackgroundView`, plus the
  Settings primitives.

---

## 12. Feature map

| Surface | Notes |
|---|---|
| Home | Continue Watching, Coming Soon, Recently Added, lazy For You / Recently Watched / Pick of the Day / Trending. No hero. |
| Library | Categories, six filters, four sorts, seven groupings, 50/250 paging window, collections, 5 s delete undo. |
| Search | Local + global, ownership filtering, Cast & Crew filmographies, recents, 200/250 ms debounce. |
| Discovery | Badges, networks/studios, genres, languages, providers; filtered grids with scoped stats. |
| Detail | Single scrolling page, lazy artwork pickers, status/taste/mood, seasons, cast scope, recommendations, share cards. |
| TV tracking | Season tabs, range pills, bulk mark/reset/date, season taste, episode share. |
| Calendar | Month heatmap, week strip, day/month list, ±1 month cache. |
| Snapshot | Cinema DNA barcode, hero stats, taste profile, Hall of Fame, Passport share. |
| Year in Review | Current year only; month/day panels, mosaic picking, scored share card. |
| Smart Hub | System smart cards, custom smart/manual collections, bulk manager, notes. |
| Settings | General, Services, Discovery, Data, Shortcuts, About. |

---

## 13. Configuration and security

- Preferences are catalogued in `Configuration/PreferenceKey.swift`; developer-only
  switches in `Configuration/AppFeature.swift`. Migrations, cache state, watermarks
  and credentials are not preferences.
- Five credentials (`tmdb`, `omdb`, `mooreMetrics`, `cloudSyncKey`,
  `cloudSyncAnonKey`) live in an AES-GCM vault in Application Support, unlocked by a
  single prompt-free Keychain master key. Migrations verify before deleting the
  source; a corrupt envelope is quarantined, never overwritten.
- App lock uses Touch ID with account-password fallback, blurs **and** disables hit
  testing, and gates the separate Settings scene.

---

## 14. Tests

70 XCTest files, 615 test functions, run as the CI merge gate. The suite uses
in-memory SwiftData containers and `MockURLProtocol`; no test makes real network
calls. `MTTestCase` cancels pending saves and resets shared state between tests.

`LibraryBenchmarkTests` is opt-in and uses disposable on-disk stores:

```bash
MEDIATRACKER_BENCH=1 swift test -c release --filter LibraryBenchmarkTests
MEDIATRACKER_BENCH=1 MEDIATRACKER_BENCH_STRESS=1 swift test -c release --filter LibraryBenchmarkTests
```

---

## 15. Where to go next

- Defects and priorities: `AUDIT-2026-12-12.md`.
- Contributor rules and known gotchas: `AGENTS.md`.
- Historical design narrative: `ARCHITECTURE.md` (below the divider, v6-era).
</content>
