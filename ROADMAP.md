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
- [ ] Fix cloud pull creating TV shows as movies (`remote.type == "TV"` vs `"TV Show"`).
- [ ] Include artwork and date fields in the sync difference check.
- [ ] Void ledger events remotely before a local purge.
- [ ] Case-insensitive collection-membership lookup.
- [ ] Backup: version gate, date-heuristic fix, and a decision on including the ledger.

### P1 · correctness
- [ ] Route remote applies through `applyWatchedState` and `WatchHistoryCoordinator`.
- [ ] Push corrected watch dates (or forbid local event mutation).
- [ ] Converge paused/archived cycles.
- [ ] Canonicalise episode IDs on the wire.
- [ ] Unique constraint on `MediaCollection.id`; migration flags only on success.

### P2 · surfaces
- [ ] Resolve `DateUtils.sameWeek` vs "Released This Week".
- [ ] Fix the Discovery add/hide affordance.
- [ ] Remove or wire up the mood banner, hero mode, unreachable categories and the
      unreachable `.onThisWeek` grid branch.
- [ ] Fix the view-options dot and poster/logo reset asymmetry.

### P3 · documentation
- [x] Rewrite `AGENTS.md`, `DOCUMENTATION.md`, `ROADMAP.md` against current code.
- [x] Add `AUDIT-2026-12-12.md`.

### P4 · performance follow-ups
- [ ] Grouped-mode caching / page-only path.
- [ ] Distinct 8 GB image budget (or delete the dead tier).
- [ ] Index `TVEpisode.showID` (needs a schema version bump).
- [ ] Split `CloudSyncService` into transport / impact / apply / push.

## Explicitly not doing

- iCloud / CloudKit sync.
- Widgets.
- Streak statistics.
- Notarization (requires a paid membership).

## Deferred

- Homebrew cask, GitHub Pages docs, Developer ID certificate, discussions.
</content>
