---
name: core-survivability-change
description: >
  Guide for modifying core survivability logic, memory pressure/hysteresis rules,
  residency budgets, lease lifecycle, or public APIs in JetsamGuardCore.
  Use when editing files under Sources/JetsamGuardCore/ or Tests/JetsamGuardTests/.
  Do not use for platform-specific adapters, iOS example apps, or external consumer integration.
---

# Core Survivability Change Workflow

## Goal
Ship safe, backward-compatible changes to `JetsamGuardCore` that preserve Zero-Dependency isolation, Swift 6 Strict Concurrency (0 warnings), and all 5 survivability invariants with full Apple Swift Testing coverage.

## Prerequisites
- Read `Sources/JetsamGuardCore/Public/ResourceWatchdog.swift` and `Sources/JetsamGuardCore/Engine/ModelResidencyRegistry.swift` before altering lease or eviction behavior.
- Read `Tests/JetsamGuardTests/ReleaseReadinessTests.swift` for existing Swift Testing patterns and synthetic timestamp injection.

## Workflow
1. **Design Within Core Constraints:**
   - Import **only `Foundation`** in every file under `Sources/JetsamGuardCore/`.
   - For extensible public reason/tag types, use the Open Enum `struct` pattern (`RawRepresentable`, `Sendable`, `Hashable`, single-value `String` `Codable`, `static let` constants) as in `RouteRejectionReason` and `LeaseStopReason`.
   - Preserve `@MainActor` caller compatibility (`isolation: isolated (any Actor)? = #isolation`) on async lease helpers.
2. **Enforce Actor Reentrancy & Eviction Order:**
   - Re-check pressure, concurrency, and residency invariants after any `await` suspension point inside `ResourceWatchdog`.
   - Always call `await handle.unload()` **before** `clearCacheAndEmit(...)` so freed Metal buffers drain to `0 MiB`.
   - Keep `releaseLease(_:at:)` strictly idempotent and propagate injected `Date?` timestamps consistently.
3. **Add Swift Testing Coverage & Sync Docs:**
   - Add regression tests under `Tests/JetsamGuardTests/` using `@Suite`, `@Test`, and `#expect`.
   - If any public symbol, default policy threshold, or error code changed, update `skills/jetsam-guard/SKILL.md` and `README.md`.

## Constraints
- Never import `UIKit`, `AppKit`, `Darwin`, `os`, `MLX`, or `FoundationModels` in `JetsamGuardCore`.
- Never disable tests (`@Test(.disabled())`) or weaken privacy/offline assertions in `FallbackAdvisor`.
- Never manually bump versions or edit `CHANGELOG.md`.

## Verification Checklist
- [ ] `swift build` completes with **0 compiler warnings**.
- [ ] `swift test` passes **100%** of tests across all suites.
- [ ] Grep `^import ` in `Sources/JetsamGuardCore/` returns only `import Foundation`.
- [ ] `skills/jetsam-guard/SKILL.md` matches any updated public APIs.
