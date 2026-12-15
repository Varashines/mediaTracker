# MediaTracker — Roadmap

What's done, what's next. The detailed defect list and priorities live in
[`AUDIT-2026-12-12.md`](AUDIT-2026-12-12.md); this file stays short.

## Done

### Process & release
- `ci.yml` runs `swift build` **and the full test suite** as the merge gate on
  `main` (the old 22-suite allowlist, the two dead suite names and the
  `continue-on-error` step are gone).
- Branch protection on `main`: required `build-and-test`, linear history.
- `release.yml` builds both architectures, signs with a self-signed identity when
  configured (stable Keychain requirement across updates), publishes DMGs and the
  GitHub Release.
- `build-only.yml` produces DMG artifacts for a branch without releasing.
- Notarization: **dropped** — a free Personal Team is rejected; DMGs are signed
  with a local/self-signed identity.
- CodeQL was removed; the app has zero SwiftPM dependencies.

### Data & sync
- Watch ledger: `WatchCycle` / `WatchEvent`, void-don't-delete, rewatches, partial
  rewatches, corrections, durable first-watch dates.
- Optional Supabase sync of tracking state, collections, cycles and events, with
  soft-delete tombstones and cursor watermarks.
- Migration-failure recovery: copy + validate before delete, next-launch restore.
- Backup retention bounded everywhere (auto JSON, recovery, pre-change, legacy).
- Search/facet infrastructure: `MediaFacetIndex`, search-text backfill, versioned
  payload/title caches.

### Product
- Year in Review with shareable scored cards.
- Weekly digest notifications and actionable watch notifications.
- Touch ID app lock with password fallback, including the Settings scene.
- Per-season cast, per-season taste, season-based cast affinity.
- Smoothed library/Home/Search/Carousel scrolling; Recently Watched caching;
  bounded prewarming and cache invalidation.

### Tooling
- Read-only MediaTracker MCP server (`Tools/MediaTrackerMCP`).

## Next — from the 2026-12-12 audit

### P0 · data safety
- [x] Fix cloud pull creating TV shows as movies (`remote.type == "TV"` vs `"TV Show"`).
- [x] Include artwork and date fields in the sync difference check.
- [x] Void ledger events remotely before a local purge.
- [x] Case-insensitive collection-membership lookup.
- [x] Backup: version gate, date-heuristic fix, and include the watch ledger.

### P1 · correctness
- [x] Route remote applies through `applyWatchedState` and `WatchHistoryCoordinator`.
- [x] Push corrected watch dates (or forbid local event mutation).
- [x] Converge paused/archived cycles.
- [x] Canonicalise episode IDs on the wire.
- [x] Enforce `MediaCollection.id` uniqueness with a launch-time unique index
      (deferred until the now-idempotent dedupe repair merges legacy duplicates).
- [x] Audit one-shot migration flags so a failed fetch or save leaves its flag
      unset and the next launch retries.

### P2 · surfaces
- [x] Resolve `DateUtils.sameWeek` vs "Released This Week" (surface renamed "This Week in History").
- [x] Fix the Discovery add/hide affordance.
- [x] Surface the four unreachable library views (In Progress, Watchlist,
      Completed, Disliked) in Smart Collections; remove the unused hero display
      mode and dead `markAllAsWatched`. The `.onThisWeek` branch is reachable now
      that the sidebar links to This Week in History.
- [x] Align poster/logo reset semantics (both reset to explicit `""`; display
      helpers fold the empty string back to the network artwork).

### P3 · documentation
- [x] Rewrite `AGENTS.md`, `DOCUMENTATION.md`, `ROADMAP.md` against current code.
- [x] Add `AUDIT-2026-12-12.md`.

### P4 · performance follow-ups
- [x] Grouped-mode caching / page-only path: finished grouped payloads are cached
      per filter + library version, and a grouped Load More slices the cached
      order instead of re-draining the library; display metadata is built once.
- [x] Image-cache 8 GB tier: the duplicated branch is gone; only the 16 GB
      threshold now differs.
- [x] Index `TVEpisode.showID` — declared in the model and repaired onto existing
      stores at launch, so no schema bump is needed.
- [x] Split `CloudSyncService` into transport / impact / apply / push (plus the
      wire-row and orchestration files). No persisted shape changed.

## Explicitly not doing

- iCloud / CloudKit sync.
- Widgets.
- Streak statistics.
- Notarization (requires a paid membership).

## Deferred

- Homebrew cask, GitHub Pages docs, Developer ID certificate, discussions.
</content>
