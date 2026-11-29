# Contributing to MediaTracker

Thanks for helping out! This is a small native macOS app (SwiftUI + SwiftData) with
strict concurrency (`Swift 6`, no external packages).

## Getting started

```bash
swift build              # debug build
swift test               # run tests (XCTest)
```

## Before you open a PR

- Run `swift build` and the relevant test class:
  `swift test --filter <TestCase>`.
- Run the full suite before merging: `swift test`. The previous SwiftData
  in-memory teardown race is fixed; do not hide failures with skips. Preserve
  the container-lifetime safeguards in deferred work and `MTTestCase` cleanup.

## Conventions

- **SwiftData**: always `guard item.modelContext != nil` before model ops; use
  `#Predicate`; use `item.commitChange()` for sync+save+broadcast.
- **Never** call `context.save()` in hot paths — use `SaveCoordinator`.
- Views are `<Feature>View.swift` structs; view models are `@Observable @MainActor`.
- Use `AppTheme` constants — never hardcode colors/spacing/times.
- No comments unless they explain *why*.

## Branch naming

Use `<topic>-<short-description>` (for example `fix/search-cutoff`).
Feature branches start from `develop`; PRs normally target `develop`. Releases
use a separate audited PR from `develop` to `main` (see `AGENTS.md`).

## GitHub state

- `main` requires the `CI` workflow to pass and linear history.
- API keys live in the macOS Keychain (``Secrets` (Services/Secrets.swift)`), never `UserDefaults`.
