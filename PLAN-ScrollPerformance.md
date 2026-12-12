# MediaTracker — Scroll Performance & Over-Engineering Plan

> **Status:** Parked proposal. No code changes made.
> **Date:** 2026-12-04
> **Branch at audit:** `feature/episode-sharing`
> **Scope:** `Sources/MediaTracker/` — vertical library/Home/Search/Calendar scroll surfaces, horizontal carousels, card/image pipeline, view-model and refresh/pagination layer.
> **Method:** read-only static inspection. No build, Instruments run, or runtime profile was performed. Findings carry a confidence marker; treat inferred items as hypotheses until Phase 0 confirms them.

---

## 0. How to use this document

- Work top-down through the phases; each phase is independently shippable.
- Every finding has an ID (`S-*` scroll, `O-*` over-engineering, `D-*` data layer) so PRs and commits can reference it.
- **Confidence:** `confirmed` = read directly in code; `inferred` = mechanism is plausible from code but runtime impact was not measured.
- **Impact** is judged against the scroll gesture, not general CPU.
- Do not skip Phase 0. The app is already heavily tuned; several "obvious" fixes are deliberately structured and should not be undone without evidence.

---

## 1. Executive summary

MediaTracker already does the expensive things right: fixed-size grid cells, `Equatable` metadata snapshots, fast-scroll suppression of shadows/crossfades, paused `TimelineView`s, hover content that returns `EmptyView`, downsampled images with request coalescing, and animation-disabled pagination appends. The remaining scroll risk is concentrated in four places:

1. **Main-actor work that fires at load-more time** — full-list grouping and recommendation recomputation while the user is at the bottom of the grid.
2. **View identity and entrance animation churn** — lazy cells replay stagger/fade animations while scrolling, and some carousel state causes row bodies to rebuild during gestures.
3. **Windowed pagination without scroll anchoring** — trimming the front and inserting pages at the top changes content offset.
4. **Background refresh replacing the visible window** — a sync tick can reload page 1 mid-scroll.

In parallel, there is meaningful dead/duplicated machinery to delete: an unreachable macOS 14 fast-scroll fallback, unused parameters and environment reads, unused view files, and two nearly identical filter snapshots.

The intended outcome after this plan is not a redesign. It is fewer hitches at page boundaries, no animation replay during flicks, fewer re-decodes when scrubbing back, and a smaller surface for future work.

---

## 2. Phase 0 — Measure before changing anything

### 2.1 Test scenarios

Use a library with at least 1,000 items. Run each twice: once with plenty of RAM, once under memory pressure (or on an 8 GB machine) because `ImageCache` changes behavior by physical memory.

| ID | Scenario | What it exercises |
|---|---|---|
| M1 | Home: slow scroll then fast flicks through every rail; swipe each horizontal carousel | Carousels, cards, image loading, fast-scroll state |
| M2 | Library → All: 10 pages down (crosses the 250-item trim), then scrub back to the top | Pagination append/trim/insert, cache retention |
| M3 | Search `the`, scroll results down and back up | Lazy cell recreation, stagger replay, search actor contention |
| M4 | Release Calendar → All Month, scroll the right pane | Non-lazy day sections, body-time grouping |
| M5 | Trigger metadata sync or a library import while scrolling M2 | Background full refresh vs. visible window |
| M6 | Open a collection with grouping enabled | Grouped-mode full scan and nested lazy containers |

### 2.2 Instruments and metrics

- **Animation Hitches** (or Time Profiler if unavailable on your macOS/Xcode version): hitch time ratio, longest hitch, hitches per scroll.
- **Time Profiler**: main-thread busy %, longest main-thread task, `MainActor.run` blocks.
- **SwiftUI instrument / view-body counts** (or `Self._printChanges()` locally on the suspicious screens): body evaluations per cell per scroll, `content()` re-runs in `ScrollingHStack`.
- **Allocations / VM Tracker**: peak memory, decode count, cache hit rate on scrub-back.
- **Signposts** (temporary, remove before merge): `loadMore`, `applyFilterResult`, `applyUpdate`, `evictOffscreenImage`, carousel `onScrollGeometryChange` action.
- **Image decode count** per scenario; ideally also URLCache hit/miss.

### 2.3 Acceptance targets

Set concrete baseline numbers in the PR that introduces the instrumentation. Suggested relative targets:

- M2: ≥30% reduction in hitch-time ratio; no main-thread task >8 ms inside `loadMoreItems`.
- M2 scrub-back: ≥90% memory-cache hit rate for images already shown.
- M1: no body re-evaluation of a carousel row caused solely by `scrollPosition` updates (if S-8 is confirmed).
- M3: no entrance animation runs for an already-seen cell when scrolling back.
- M5: no window reset / scroll jump when a sync lands.
- No visual regression in card chrome, hover, or transitions.

---

## 3. Phase 1 — Scroll-time main-thread work

### S-1 · Filtered grid load-more does O(n) main-actor work (confirmed, high)

**Where:** `Features/Library/Views/FilteredLibraryGridView.swift:317-339`; helpers at `:51-72`, `:425-430`.

**What:** every page append runs, inside `MainActor.run`:

- `refreshWeekdayGroups()` — `Dictionary(grouping:)` over **all** accumulated items plus a sort, even for filters that never display `weekdayGroups`.
- `recomputeRecommendationData()` — a full `filter`/`contains` pass over all items.
- Both mutate `@State` (`weekdayGroups`), causing an extra full grid body pass at the same moment as the append.

**Why it matters:** this fires exactly when the last cell appears, i.e. during the scroll gesture.

**Fix direction:** group only when `filter.type == .onThisWeek`; derive weekday buckets incrementally on append (or move grouping to the actor result); recompute recommendation inputs only when taste/type data changes, or off-main. Do not mutate `weekdayGroups` for unrelated filters.

**Verify:** signpost `loadMoreItems`; confirm no `Dictionary(grouping:)` in the page-append path for a genre filter.

**Effort:** S · **Risk:** low.

### S-2 · Image eviction churn on scroll-away (confirmed code, inferred impact, high)

**Where:** `Views/MediaThumbnailView.swift:282-287` → `Services/ImageCache.swift:201-227`; adaptive cache sizing at `:126-137`.

**What:** while `effectiveFastScrolling` is true, every card that disappears schedules a 500 ms delayed eviction. A fast horizontal or vertical flick continuously evicts decoded images — including images just prewarmed — then re-downloads/re-decodes them on scrub-back. The eviction task also mutates `cacheKeysByURL`, `trackedURLOrder` (linear `removeAll`), and `lastRequestedAt`.

**Why it matters:** the cache is already RAM-adaptive (1,500 images / 256 MB on ≥16 GB; 400 / 64 MB below). This path bypasses that policy on exactly the machines where it is most generous.

**Fix direction:** remove the scroll-away eviction entirely, or gate it to low-RAM machines (`physicalMemory < 8 GB`) or to when the cache is near its count limit. Let NSCache/memory-pressure handle eviction. Keep the existing "cell came back" timestamp guard if any deferred eviction remains.

**Verify:** M1/M2 decode count and scrub-back cache hit rate before/after; peak memory must stay within budget on 8 GB.

**Effort:** S · **Risk:** memory regression on 8 GB — measure.

### S-3 · Pagination window trim/insert without anchoring (confirmed mechanism, inferred impact, high)

**Where:** `Features/Library/Coordinators/LibraryRefreshCoordinator.swift:149-160` (append + `trimDisplayedWindow`) and `:224-231` (insert at index 0); `ViewModels/PaginationState.swift:16-18`; `ViewModels/DisplayCache.swift:40-46`; tests cover offsets only (`Tests/.../Phase4ArchitectureTests.swift:46-76`).

**What:** the grid retains 250 items. After that, each load-more appends 50 and removes 50 from the front. Scrolling back to the top inserts 50 at index 0 when the first cell appears. Both operations change content height above the viewport. Animations are disabled, but that hides the animation, not the offset jump. The top-insert path is especially suspect: at offset 0, the new items become the visible content.

**Fix direction (pick after measurement):**
- Retain the window while the user is actively scrolled and trim only after idle / on return to top.
- Anchor the viewport around a stable item ID (`ScrollPosition`/`scrollTo` to the previous first-visible item) when mutating the prefix.
- Or keep a spacer of the removed content height so offsets stay stable.
- Add a UI-level regression test/manual checklist for both append-trim and prepend.

**Verify:** M2, watching the visible item across page boundaries; no jump when inserting previous pages.

**Effort:** M · **Risk:** medium — scroll-position bugs are easy to introduce.

### S-4 · Background full refresh replaces the visible window (confirmed, medium-high)

**Where:** `Services/MediaStateService.swift:86-94` (debounced full refresh); `Features/Library/Views/ContentView.swift:329-351` (`MediaStateLeafObserver` handler); `LibraryRefreshCoordinator.swift:47-53,82-93`; same pattern in `FilteredLibraryGridView.swift:201-213,432-462`.

**What:** a full-refresh broadcast triggers `performUpdate`, which clears the display when not "soft" and later writes page 1. A sync/import landing while the user is deep in a 250-item window replaces the window and can jump the scroll.

**Fix direction:** preserve the window on background refreshes (soft update), or re-fetch the same offset window and merge; only reset pagination on an explicit user-initiated filter change. Also remove the `lastChangedItemID` branch used to classify full refreshes in `FilteredLibraryGridView` — it can be stale.

**Verify:** M5; scroll depth and visible item survive the sync.

**Effort:** M · **Risk:** medium (correctness of list contents).

### S-5 · Single-item broadcast loses updates (confirmed mechanism, medium)

**Where:** `Services/MediaStateService.swift:24,47-55`; consumer at `Views/MediaStateLeafObserver.swift:18-22`.

**What:** one shared `lastChangedItemID` slot plus a counter. If two items change before SwiftUI re-evaluates, only the final ID is applied; earlier rows stay stale until a full refresh.

**Fix direction:** broadcast a small set/queue of changed IDs, or have the leaf drain pending IDs. Keep the existing counter semantics for observation.

**Verify:** unit test that posts two IDs in one run-loop turn and asserts both are delivered.

**Effort:** S/M · **Risk:** low.

---

## 4. Phase 2 — Card and carousel polish

### S-6 · For You / Pick of Day card cost (confirmed code, inferred impact, medium)

**Where:** `Views/ForYouCompactCard.swift:42-81` (`.ultraThinMaterial` capsule + always-on black shadow), `:28,88,103-122` (three `CachedImage`s: backdrop, poster, logo), `:140-148` (entrance animation).

**What:** every compact card pays for a material blur and a tag shadow at rest, plus up to three image loads/cache lookups. Cards are few (~6–10), so impact is bounded, but this is the heaviest per-card effect in the Home rails.

**Fix direction:** use the flat capsule fill already used by `HoverPill`; drop the rest-state tag shadow (keep it on hover); consider whether all three artwork layers are needed at rest. Re-measure before removing artwork.

**Verify:** M1, horizontal scroll of For You and Pick of Day.

**Effort:** S · **Risk:** visual change — needs design sign-off.

### S-7 · Fast-scroll trigger churn (confirmed mechanism, medium)

**Where:** `Views/ScrollingHStack.swift:12,33,83-102`; compare threshold 40 in `ScrollVelocityTracker.swift:53,62`.

**What:** threshold is 30 pt/s — below normal trackpad motion, so the flag flips at gesture start. The row body reads `state.isFastScrolling` at `:33` and rebuilds `content()` on each flip. The debounce task is armed on every geometry change, and at gesture end it writes `isFastScrolling = false` and `scrollTask = nil` unconditionally (even if already false), causing extra invalidations. While hovering, the chevron conditions additionally subscribe the row body to `progress` every 2%.

**Fix direction:** raise the threshold / add hysteresis; arm the end-of-gesture task only when fast mode turns on; skip no-op writes; isolate the chevrons into a child that reads `progress`, leaving the row body independent.

**Verify:** M1 with signposts on the geometry action; count row-body evaluations per gesture.

**Effort:** S/M · **Risk:** low.

### S-8 · Verify `ScrollPosition` binding behavior (inferred, potentially high)

**Where:** `Views/ScrollingHStack.swift:18,29` — `@State private var scrollPosition = ScrollPosition(edge: .leading)` bound via `.scrollPosition($scrollPosition)`.

**What:** `ScrollPosition` is a two-way binding in macOS 15+; SwiftUI may write it as the view scrolls. If so, each write invalidates the `@State` owner, re-evaluating the row body and re-running `content()` — defeating the careful `ScrollTracker`/threshold design.

**Action first:** profile M1 and inspect view-body counts for `ScrollingHStack` during a horizontal swipe. Do not refactor on suspicion.

**If confirmed:** keep live offset in the existing non-observed `ScrollTracker`, and use a reference-type holder or drive chevron scrolling through a `ScrollViewReader`/`scrollTo` without a per-frame state write. Options must preserve the chevron behavior.

**Effort:** M · **Risk:** medium (scroll assist behavior).

### S-9 · Search entrance animations replay while scrolling (confirmed, medium)

**Where:** `Features/Search/Views/SearchView.swift:315-359` (no `.trackFastScrollingEnv()`), stagger applied at `:627,670,786`; `Views/StaggerModifier.swift:15-27`.

**What:** lazy result cells are recreated during scrolling; the first 12 (`modulo * 2`) replay opacity/offset springs because the ambient fast-scroll flag is always false on this screen.

**Fix direction:** attach `trackFastScrollingEnv()` to the search results scroll view, or remove the stagger from result grids (keep it only for the initial reveal). Prefer the env fix so the first appearance still staggers.

**Verify:** M3, scroll down/back; no repeated fades.

**Effort:** S · **Risk:** low.

### S-10 · Calendar day sections are not lazy (confirmed structure, low-medium)

**Where:** `Features/Calendar/Views/ReleaseCalendarView.swift:686-706` (plain `VStack` of day sections, each with a `LazyVGrid`), body-time grouping at `:689-693`, repeated `filtered` calls at `:297-306`/`:553`.

**What:** every day section is constructed eagerly inside a `ScrollView`; grouping/sorting runs in body whenever selection or data changes.

**Fix direction:** make the day container lazy; cache grouped/sorted output in `@State` keyed by `calendarData` (this pattern already exists elsewhere in the app).

**Verify:** M4.

**Effort:** S/M · **Risk:** low.

### S-11 · Unconditional `scrollClipDisabled()` defeats fast-scroll clipping (confirmed, low-medium)

**Where:** `Views/FeaturedUpcomingCarousel.swift:22`; `Views/RecentlyAddedRow.swift:26` (file is unused — see O-8); `Views/ScrollingHStack.swift:33` sets `.scrollClipDisabled(!state.isFastScrolling)`.

**What:** the outer unconditional modifier forces clipping off all the time, so the intended "clip during fast scroll" optimization never applies.

**Fix direction:** remove the outer modifier, or parameterize it from the carousel state so the row's conditional remains authoritative.

**Verify:** M1; compare compositing during a fast swipe.

**Effort:** S · **Risk:** low.

### S-12 · Progress header rebuilds the trailing accessory (confirmed, low-medium)

**Where:** `Views/HomeCarouselSection.swift:82-88,115-131`; `Views/SectionHeader.swift:41-60`.

**What:** `CarouselProgressHeader.body` reads `state.progress` and passes it into `SectionHeader`, whose body also invokes `trailingAccessory()`. Every 2% progress tick therefore rebuilds the header **and** the filter pills / accessory `AnyView`, even though only the 4 pt progress bar changed.

**Fix direction:** split the progress bar into its own leaf view that reads the observable state; pass static values to the rest of the header. `TrendingSectionHeader` already does the isolated-reader pattern.

**Verify:** M1, count `ContinueWatchingCarousel` filter-pill body evaluations during a swipe.

**Effort:** S · **Risk:** low.

### S-13 · Entrance animation replays on card recreation (inferred, low-medium)

**Where:** `Views/ForYouCompactCard.swift:140-148`.

**What:** `hasAppeared` is per-view-instance `@State`; when a lazy stack recreates a card, it fades/slides in again. Same class of issue as S-9.

**Fix direction:** remove the entrance animation from carousel cards or gate it on first appearance of the row, not the card.

**Effort:** S · **Risk:** low (visual).

### S-14 · Sparkle badge shadow always on (confirmed code, low)

**Where:** `Views/SmartBadgeView.swift:83-87`.

**What:** `.shadow(radius: 6)` is attached at rest to every sparkle badge, adding an offscreen pass per affected card.

**Fix direction:** replace with a flat glow/border, or suppress during fast scrolling via the existing environment.

**Effort:** S · **Risk:** visual.

### S-15 · `CachedImage.task(id: url)` ignores `targetSize` (latent, low)

**Where:** `Views/CachedImageView.swift:63`; cache lookup in `init` at `:39` and `:115`.

**What:** if the same view identity is reused with a different target size, it will not reload. Current call sites keep sizes fixed, so this is latent. The init-time lookup plus the `attemptLoad` lookup duplicate a cheap NSCache read.

**Fix direction:** key the task on `(url, targetSize)`; optionally remove the redundant init lookup if profiling shows no benefit.

**Effort:** S · **Risk:** low.

### Smaller, likely unmeasurable

- `ForYouCarousel.swift:43` `items.firstIndex(where:)` per card (O(n²) over ~10 items).
- `MainLibraryView.swift:109` recreates the `GridItem` array per body. Make it static.
- `MediaThumbnailView.swift:469` `isAppeared` opacity gate without animation — harmless.

---

## 5. Phase 3 — Over-engineering / dead code

All of these are deletion or consolidation candidates. None should change behavior.

### O-1 · Dead fast-scroll fallback (confirmed)

`Package.swift:6-8` targets macOS 15, so `if #available(macOS 15, *)` in `Views/ScrollVelocityTracker.swift:56` is always true. `ScrollVelocityTracker` (`:4-45`) and the `else` branch (`:83-87`) are unreachable. The test at `Tests/.../Phase2PerformanceTests.swift:37-55` asserts nothing (`false == false`, `nil == nil`).

**Action:** delete the legacy view and branch; delete or rewrite the test; keep one tracker (`FastScrollingModifier`'s macOS 15 path). Document `ScrollingHStack` as the sole horizontal tracker.

### O-2 · Unused carousel parameter

`ScrollingHStack.space: String` (`:4,7`) is stored but never read; call-site `scrollSpace` strings exist only to feed it. Remove the parameter and the strings.

### O-3 · Unused environment declarations

`isFastScrolling` is declared and never read in:

- `Features/Library/Views/MainLibraryView.swift:29`
- `Features/Home/Views/HomeViewSections.swift:19`
- `Features/Library/Views/FilteredLibraryGridView.swift:13`
- `Features/Discovery/Views/DiscoveryHubView.swift:15`

Remove them. (If Phase 0 shows the flag flips re-evaluate these bodies, removal is also a perf fix; if not, it is cleanup.)

### O-4 · Unused stored properties

- `Views/LibraryGridSection.swift:8,9,12` — `recentlyAdded`, `featuredCarouselItems`, `selectedNetworks` are never used.
- `Views/MainMediaGrid.swift:69` and `Views/GroupedMediaGrid.swift:55` — `@Environment(\.modelContext)` unused.
- `Views/MediaThumbnailView.swift:21,99,112,157` — `staggerIndex` is stored and never read (all call sites pass it).
- `Views/ForYouCompactCard.swift:5,12` — `staggerIndex` participates only in `==`; `ForYouCarousel` computes it with `firstIndex`.

Remove the parameters/lookups or actually apply them. The current state is pure plumbing.

### O-5 · Dead image-pipeline parameters

`ImageCache.get(forKey:targetSize:priority:alwaysPreserveAlpha:)` (`Services/ImageCache.swift:345-459`) never reads `priority` or `alwaysPreserveAlpha`. Notably, `YearReviewSharePopup.swift:211` passes `.critical`, which currently does nothing. Either implement priority (reserve in-flight slots for visible/normal work) or delete the parameters. `PrewarmScope.detail` is unused.

### O-6 · `versionHash` is test-only

Written in `Models/MediaThumbnailMetadata.swift:93,126,176`, read only by `Tests/.../Phase1StabilityTests.swift:154-180`. Either use it as the `Equatable`/identity key or delete it.

### O-7 · Duplicate filter snapshots

`ViewModels/MediaViewModel.swift:4-31` (`FilterSnapshot`) and `Features/Library/Views/MainLibraryView.swift:42-70` (`GridFilterKey`) encode the same fields. Keep one type.

### O-8 · Dead view files

No references anywhere:

- `Views/RecentlyAddedRow.swift`
- `Views/LibraryHeaderView.swift`
- `Views/DetailSkeletonView.swift`

Delete after a final `grep` (including previews).

### O-9 · Prewarm-session layering

Three overlapping owners call `beginPrewarmSession(.libraryViewport)`:

- `ViewModels/DisplayCache.swift:62`
- `Features/Library/Coordinators/LibraryRefreshCoordinator.swift:162,234`
- `Features/Library/Views/FilteredLibraryGridView.swift:342`

`beginPrewarmSession(scope:)` cancels every task in the previous session of the same scope (`ImageCache.swift:243-254`), so a load-more can cancel first-page prewarming and vice versa. `cancelPrewarming()` is also called globally on disappear/sleep.

**Action:** one session owner per viewport, or per-page/session keys that do not supersede siblings. Keep the in-flight cap and low-priority behavior.

### O-10 · `MediaThumbnailView` equality duplication

The metadata path snapshots ~20 fields that `MediaThumbnailMetadata` already snapshots, and the manual `==` (`MediaThumbnailView.swift:25-53`) duplicates synthesized equality. It also ignores `action`, `namespace`, and `staggerIndex`. On the item path, `:315` and `:343-344` still read the live `item`, so the capture is not fully protective.

**Action:** for the metadata path, compare `metadata` plus configuration flags. For the item path, keep a small value snapshot (deletion safety) but stop reading live `item` where the captured value exists. Do this only when touching the file; it is maintainability, not a measured scroll win.

### O-11 · Parallel carousel implementations

`ScrollingHStack`/`HomeCarouselSection`, `AnimatedCarousel` (`Views/AnimatedCarousel.swift`), and bespoke horizontal `ScrollView`s in `ForYouCarousel`, `FeaturedUpcomingCarousel`, `TrendingCarousel`, `WatchedThisWeek`, `RecentlyAddedRow`. Consolidation is possible but riskier than the rest of this list. Defer.

### O-12 · Image-size waste

- `Views/PosterView.swift:15,37` decodes `.thumbMedium` (400×600) into a 260×390 frame (~2.4× pixels). Add a `thumbDetail` size or reuse `.thumbSmall`/medium appropriately.
- `Views/TrendingPosterCard.swift:77` hardcodes `CGSize(160, 240)` instead of `.thumbSmall`. It currently matches, but will drift.

### O-13 · Non-sharing "shared" actor

`ScopedStatsActor.shared(modelContainer:)` (`Services/ScopedStatsActor.swift:57-60`) constructs a new actor; callers instantiate directly (`FilteredLibraryGridView.swift:372`). Caching lives in a static store, so this is setup churn. Low priority.

### O-14 · Minor cache-policy drift

`MediaFilterActor.swift:113-125` evicts via `keys.first` on a dictionary, not insertion order, so the intended alternating-filter LRU behavior does not hold. `applySmartRules` (`:952-954`) is a one-caller wrapper. Low priority.

---

## 6. Phase 4 — Data-layer refresh work (larger, optional)

These affect refresh latency and CPU during background work more than per-frame scrolling. Do not bundle them with the scroll fixes; they carry more correctness risk.

### D-1 · Home does multiple full-library scans (confirmed, high for refresh latency)

`Services/HomeCategoryProcessor.swift:81-92` runs one full fetch **per streaming badge**, then state-candidate and transition fetches, then re-hydrates candidates twice (`:127-129,141-143`) and runs a separate recently-added query (`:147-156`). Home reloads on every `filterSubject` send (initial load, category switch, wake, full-refresh ticks).

**Direction:** one union predicate/candidate fetch, cached by `libraryChangeToken`; hydrate metadata once.

### D-2 · Grouped mode scans the whole library and converts metadata twice (confirmed)

`Services/MediaFilterActor.swift:323-326` applies `fetchLimit` only when `groupBy == .none`. Grouped browsing drains all rows (`:337-345`), `MediaGrouping.swift:27` maps every item to metadata, then `MediaFilterActor.swift:431-440` maps again. `.onThisWeek` is always grouped (`ViewModels/FilterState.swift:38-40`), so that screen always pays.

**Direction:** paginate grouped mode or convert once and share; avoid the second `toMetadata` pass.

### D-3 · Search runs a full pass per 50 ms keystroke (confirmed)

`Features/Search/ViewModels/SearchViewModel.swift:132-146` debounces only 50 ms, then `:346-372` runs `filterAndSort(limit: 500)` on the shared `MediaFilterActor` (`:1207-1219`), which also serves load-more and Home.

**Direction:** longer debounce, cancel-before-refine, page the preview, and consider a separate actor or priority lane for interactive search.

### D-4 · `libraryChangeToken` over-invalidates (confirmed)

`Services/MediaStateService.swift:29-31` mixes full-refresh and single-item counters. Every one-item tick invalidates refined-order/count caches (`LibraryRefreshCoordinator.swift:60-61,126-127`; `SearchViewModel.swift:354-355`), so the next load-more or search reruns full refinement even for unrelated filters.

**Direction:** scope invalidation by category/filter key; keep a coarse token only where cheap.

### D-5 · Discovery facet cache goes stale (confirmed)

`ViewModels/DiscoveryCache.swift` is populated only when `cachedGenres.isEmpty` (`Features/Library/Views/ContentView.swift:76-88`) and is never invalidated on library change; `MediaFilterActor.fetchLibraryMetadata` is the real source. One owner, version-keyed by `libraryChangeToken`.

### D-6 · Remaining main-actor derivation

- Prewarm URL arrays and session start inside `DisplayCache.applyFilterResult` (`:50-91`), called inside an animation block.
- Mood colors `prefix(10).compactMap { Color(hex:) }` on every single-item change (`ContentView.swift:606-609`).
- `recomputeRecommendationData` on every load-more (`FilteredLibraryGridView.swift:338,425-430`) — overlaps with S-1.
- Sidebar selection does a synchronous main-context fetch (`ContentView.swift:62-64`).

Move derivations into the actor result or a detached task where they do not touch UI state.

---

## 7. Suggested sequencing

| Package | Contents | Estimate | Risk |
|---|---|---|---|
| **P0** | Instrumentation + baseline (M1–M6) | 0.5 d | none |
| **P1** | S-1, S-3 (load-more work + anchoring) | 1.5–2 d | medium |
| **P2** | S-2, O-9, S-15 (image eviction + prewarm ownership) | 1 d | medium (memory) |
| **P3** | S-6, S-7, S-9, S-11, S-12, S-13, S-14 | 1.5–2 d | low |
| **P4** | S-8 verify/fix; S-10 calendar | 1 d | medium/low |
| **P5** | S-4, S-5, D-4 (refresh window + broadcast correctness) | 1.5–2 d | medium |
| **P6** | O-1 … O-8, O-10, O-12, O-13, O-14 cleanup | 1–1.5 d | low |
| **P7** | D-1, D-2, D-3, D-5 data-layer refactors | 4–6 d | high |
| **P8** | Re-measure all scenarios; keep/revert per A/B | 0.5 d | none |

Recommended first PR after P0: **P1** plus the signposts, because it targets the two most likely user-visible hitches (bottom-of-grid load and page-window jumps). Ship cleanup (P6) separately and early if you want a quick, safe reduction in surface area.

---

## 8. Do not change (unless Phase 0 contradicts)

- `.equatable()` cells and captured metadata snapshots.
- Fixed 160×240 grid frames.
- Fast-scroll suppression of shadows/crossfades and hover reset.
- Paused / 60 s `TimelineView` cadence.
- `HoverMetadataPills` returning `EmptyView` off hover; flat fills instead of materials.
- `CardHoverChrome` keeping a structural-stable shadow modifier.
- Downsampling, request coalescing, decode/in-flight limits in `ImageCache`.
- Animation-disabled transactions around pagination mutation (keep the mechanism; add anchoring).
- `loadCompletedCollectionIDs` re-fetching only on collection change.
- The leaf-observer pattern for invalidation counters.

---

## 9. Open questions for Phase 0

1. Does `.scrollPosition($scrollPosition)` write `@State` per frame on this OS? (S-8; decide before any refactor.)
2. Does an idle radius-0/clear shadow cost anything measurable? (`CardHoverChrome.swift:35-41`.)
3. Do `.ultraThinMaterial` circles at `.opacity(0)` still force offscreen passes? (`SmartCollectionsHubView.swift:349-352,436`.)
4. On 8 GB, does removing scroll-away eviction push peak memory over budget? (S-2.)
5. Which dominates M2 hitches: load-more main-thread work, prefix trim, or image decode? (S-1 vs S-3 vs S-2.)

---

## 10. Appendix — surface map

| Surface | Primary files |
|---|---|
| Library (All/Movies/TV/Completed) | `MainLibraryView.swift`, `LibraryGridSection.swift`, `MainMediaGrid.swift`, `GroupedMediaGrid.swift`, `LibraryRefreshCoordinator.swift` |
| Home | `HomeViewSections.swift`, `HomeCarouselSection.swift`, `ContinueWatchingCarousel.swift`, `FeaturedUpcomingCarousel.swift`, `ForYouCarousel.swift`, `PickOfDayCarousel.swift`, `TrendingCarousel.swift`, `WatchedThisWeek.swift` |
| Search | `SearchView.swift`, `SearchViewModel.swift` |
| Calendar | `ReleaseCalendarView.swift` |
| Filtered discovery grid | `FilteredLibraryGridView.swift` |
| Horizontal scroll plumbing | `ScrollingHStack.swift`, `ScrollVelocityTracker.swift`, `CarouselScrollState.swift`, `StaggerModifier.swift` |
| Card/image pipeline | `MediaThumbnailView.swift`, `CachedImageView.swift`, `ForYouCompactCard.swift`, `TrendingPosterCard.swift`, `CardHoverChrome.swift`, `ImageCache.swift` |
| State/invalidation | `MediaViewModel.swift`, `DisplayCache.swift`, `PaginationState.swift`, `MediaStateService.swift`, `MediaStateLeafObserver.swift` |
| Filtering/grouping | `MediaFilterActor.swift`, `MediaGrouping.swift`, `HomeCategoryProcessor.swift` |
