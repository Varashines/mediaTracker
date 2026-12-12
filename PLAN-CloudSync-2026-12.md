# MediaTracker — Cloud Sync Fix Plan

> **Status:** proposed. No code changed for this plan yet.
> **Baseline:** 10.6.1 · `0ae53a5` · audit in `AUDIT-2026-12-12.md`.
> **Scope:** the Mac client and the wire contract. Android/MCP only insofar as
> their payloads must keep working.

## 1. Goals and non-goals

**Goals**
- No data loss: a sync must never delete or overwrite history the user can see.
- Convergence: two Macs (and eventually Android) end up with the same tracking
  state without manual repair.
- Every apply goes through the model's own mutation path so derived state
  (counters, badges, progress) cannot drift.

**Non-goals**
- Real-time sync, CRDTs, or merging simultaneous edits.
- Syncing the catalog (titles, artwork, cast, episodes) — still rebuilt from TMDB.
- Changing the Supabase schema except in Phase D.

## 2. Invariants

1. **Tracking state only.** Media state, taste, soft-delete, date-added, theme
   palette, episode watch state, collections, cycles, events.
2. **Soft delete first.** Deletes are flags/tombstones; no remote row deletions.
3. **Events are immutable except `voidedAt`.** Corrections are void + reinsert.
4. **Save before checkpoint.** The watermark advances only after a successful save,
   and never when any row failed to decode.
5. **Remote applies use model mutation paths** (`applyWatchedState`,
   `WatchHistoryCoordinator`), not raw field assignment.
6. **No orphans.** A cycle/event may only exist locally if its media item does.

## 3. Findings addressed

| Audit item | Phase |
|---|---|
| V1 TV shows created as movies on pull | A1 |
| V4 membership lookup is case-sensitive | A2 |
| M5 episode ids canonical on the ledger but not the wire | A3 |
| M6 `MediaCollection.id` not unique | D2 |
| V2 artwork/date-only changes never sync | B1 |
| V3 hard purge orphans remote history | B2 |
| M3 corrected watch dates never propagate | B3 |
| M13 `performSync` never advances the watermark | B4 |
| M1 episode apply bypasses `applyWatchedState` | C1 |
| M2 state apply bypasses `WatchHistoryCoordinator` | C2 |
| M4 paused/archived cycles never converge | C3 |
| M12 lexicographic watermark comparison | B4 |
| 2,126-line service | D1 |

## 4. Phases

### Phase A — type and identity (P0, smallest shippable)

**A1. Media type on pull.** Stop comparing `remote.type == "TV"`. Use the same
canonicalisation the backup importer already has
(`MediaItemData.canonicalMediaType(for:id:)`): accept `"TV"`, `"TV Show"`,
`"Series"`, `"series"`, and fall back to the `tv_`/`movie_` id prefix. Then create
the stub with the resolved type.

- Files: `CloudSyncService.applyRemoteMedia`, `LibraryImportExport.MediaItemData`.
- Test: a remote row with `type: "TV Show"` must create a `tvShow` and call the TV
  refresh path; `type: "TV"` must behave identically.

**A2. Case-insensitive membership.** Key the collection dictionary by
`id.uuidString.lowercased()` and look rows up the same way (push already does this).

- File: `CloudSyncService.applyRemoteCollectionItems`.
- Test: mixed-case collection id and media id round-trip.

**A3. Canonical episode ids on the wire.** Push and pull through
`EpisodeIdentifier.canonical` so `tv_123_s1_e1` and `123_1_1` match. Normalise on
read; write canonical from now on.

- Files: `CloudSyncService` push/pull episode paths, `RemoteEpisode`.
- Test: legacy-form remote row updates a canonical local episode.

**A4. Duplicate collection ids (interim).** Until the unique constraint lands in
Phase D, deduplicate on fetch deterministically (oldest `updatedAt`, then UUID) and
log a warning rather than picking arbitrarily.

### Phase B — completeness and safety

**B1. Full media diff.** `differs` must include poster URL, custom poster, theme
palette fields and `date_added`, not only state/taste/soft-delete. Apply each field
independently and keep the last-edit-wins rule per field group.

**B2. Purge without orphaning history.** Before a hard purge, void every active
event and tombstone every open cycle remotely (or keep the local rows until the
void is acknowledged). Another device must not resurrect a purged title's history.

**B3. Corrected dates.** Pick one policy and enforce it everywhere:
- **Preferred:** correction = void the old event, insert a corrected one (keeps the
  immutability invariant and propagates naturally).
- Alternative: allow `watchedAt` mutation and add it to the push filter.
Either way, `applyRemoteWatchEvents` must be able to apply the result.

**B4. One watermark model.** `performSync` and `performSelectiveSync` share the
cursor, the 5 s backoff and the parse-then-compare rule (never compare ISO strings
lexicographically). Both save before advancing.

### Phase C — invariant routing

**C1. Episode applies.** Route `applyRemoteEpisodes` through
`TVEpisode.applyWatchedState(...)` (with `recordHistory: false`) so season/show
counters, `cachedRuntime`, `remainingEpisodesCount`, badge invalidation and
interaction dates stay correct.

**C2. State applies.** Route pulled `stateValue` changes through a
`WatchHistoryCoordinator` entry point marked as remote, so rewatch cycles are
opened/closed and `rewatchCount` moves without echo-looping a push.

**C3. Cycle convergence.** Include `stateRaw` (paused/archived) in the cycle
ordering key and allow scope widening to converge.

**C4. Orphan prevention.** Refuse to insert a cycle/event whose media is absent;
drop events whose cycle is absent.

### Phase D — structure and schema

**D1. Split `CloudSyncService`** into transport, impact, apply and push types.
**D2. Schema V2:** `@Attribute(.unique)` on `MediaCollection.id`, index on
`TVEpisode.showID`, with the first real `MigrationStage`.
**D3. Generic in-flight coalescer** shared with `APIClient`.
**D4. Episode-id backfill** if any non-canonical ids are found on the wire.

## 5. Test matrix

| # | Scenario | Expected |
|---|---|---|
| 1 | Mac A pushes a show, Mac B pulls | TV show, correct refresh path |
| 2 | Poster edited on A, nothing else | B shows the new poster |
| 3 | Unwatch on A | B unwatches; counters drop |
| 4 | Rewatch started on A | B shows re-watching with a new cycle |
| 5 | Rewatch paused by a new season on A | B converges to paused |
| 6 | Collection membership edited on A with lowercase ids | B applies it |
| 7 | Episode watched in legacy id form | Canonical local episode updates |
| 8 | Title purged on A | B does not resurrect its history |
| 9 | Watch date corrected on A | B reflects the correction |
| 10 | Malformed row in a page | Skipped, watermark not advanced |
| 11 | Sync interrupted mid-save | No checkpoint; retry converges |
| 12 | Two Macs alternate states offline | Last edit wins, no duplicates |

## 6. Rollout

- Ship in order A → B → C → D. Each phase is independently testable and
  revertible; only D changes the schema.
- Verification: extend `CloudSyncScenarioTests` with the matrix above using
  `MockURLProtocol` and two in-memory containers.
- Manual check on a second Mac if one is available; otherwise the integration
  tests are the contract.
- Every phase ends with `swift test` green and a manual two-container run.

## 7. Open questions

1. **Corrected-date policy** — void + reinsert (preferred) or mutable `watchedAt`?
2. **Custom poster sync** — currently excluded; include it or keep it local?
3. **Purge semantics** — void remote events, or keep a tombstone row?
4. **Second device** — is a Mac↔Mac or Mac↔Android pairing actually in use? This
   sets the priority of A1/A2 relative to the single-device experience.
</content>
