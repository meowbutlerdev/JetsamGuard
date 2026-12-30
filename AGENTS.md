# AGENTS.md

## Project Overview
- **Purpose:** Swift 6 runtime survivability middleware for on-device LLMs on Apple Silicon (iOS 17+ / macOS 14+), preventing Jetsam OOM kills, multi-model load crashes (`mlx-swift-lm #498`), thermal stalls, and `SystemLanguageModel` 4,096-token overflows.
- **Tech Stack:** Swift 6.0 (Strict Concurrency mode), Swift Package Manager, Apple Swift Testing (`import Testing`). Zero external package dependencies.
- **Entry Points:**
  - `Sources/JetsamGuardCore/Public/ResourceWatchdog.swift` (core runtime actor, leases, pressure/thermal/background defense)
  - `Sources/JetsamGuardCore/Public/FallbackAdvisor.swift` (deterministic hybrid routing & privacy gate)
  - `Sources/JetsamGuardAdapters/AppleSystemTelemetryProvider.swift` (iOS/macOS telemetry & `recommendedForCurrentDevice()`)
  - `Sources/JetsamGuardCLI/main.swift` (`doctor` and `simulate` CLI)

## Commands
Run these commands to verify changes before finishing any task:
- **Build:** `swift build`
- **Test:** `swift test` (single suite/test: `swift test --filter <Name>`)
- **CLI Smoke Check:**
  - `swift run jetsam-guard-cli doctor --json`
  - `swift run jetsam-guard-cli simulate --scenario multi-model-20 --json`
- *(In nested macOS sandboxes where `sandbox-exec` is restricted, pass `--disable-sandbox`.)*

## Architecture & Conventions
- **Strict Dependency Boundary:** `JetsamGuardCore` must import **only `Foundation`** (no `UIKit`, `AppKit`, `MLX`, `os.Logger`, `FoundationModels`, or third-party packages). Platform APIs and conditional bridges belong strictly in `JetsamGuardAdapters`.
- **Swift 6 Strict Concurrency:** All targets compile in Swift 6 mode with **0 warnings** as a hard gate. Never silence concurrency checks with unsafe workarounds when an actor or `NSLock` is appropriate.
- **5 Survivability Invariants:**
  1. Immediate pressure escalation (`.nominal -> .elevated -> .critical -> .emergency`); de-escalation requires sustained headroom for `recoveryCooldownSeconds` (default `5s`).
  2. `totalResidentModelBytes` never exceeds `maxResidentModelBytes`; active leases (`activeLeaseCount > 0`) are never unloaded mid-inference (mark `pendingEviction`, unload + `clearCache()` on final lease exit); always call `unload()` **before** `clearCache()`.
  3. `.serious` thermals cap concurrency to `1` and require quantized KV cache; `.critical` rejects new local MLX workloads and signals `LeaseContext` early-stop when configured.
  4. Escalate past `SystemLanguageModel` above `Int(4096 * safetyRatio)` (`3,276`). Never leak `.strictOnDevice` or `requiresOffline` requests to cloud routes.
  5. Every `JetsamGuardError` exposes stable `code`, quantitative byte metrics, and concrete `remediation`. Extensible reason types (`RouteRejectionReason`, `LeaseStopReason`) use the Open Enum `struct` pattern.
- **Branching & Releases:** `main` is the single long-lived branch (both latest development and release branch) and is protected. Always cut a short-lived branch from `main` (e.g., `feat/...`, `fix/...`) and merge via Pull Request after `verify` CI passes.
- **Commits & Versioning:** Follow Conventional Commits. Versions and `CHANGELOG.md` are automated by Release Please (`.github/workflows/release-please.yml`) on `main` (SwiftPM tags omit `v`, e.g. `1.0.0`).
- **Docs Links:** For links to files, sections, or images within this repository in public markdown docs, use absolute GitHub URLs (`https://github.com/meowbutlerdev/JetsamGuard/...`) instead of relative paths so they do not break on external registries. External third-party URLs (e.g., Swift Package Index, official docs) should keep their own direct URLs.

## Boundaries
- **Always:**
  - Create a dedicated branch from up-to-date `main` before making edits; keep `main` always releasable.
  - Run `swift build` and `swift test` (0 warnings, 100% pass) before concluding.
  - Keep changes scoped to the requested task; read sibling modules before introducing new patterns.
  - Keep `README.md`, all localized README variants (`README.*.md`, if present), and `skills/jetsam-guard/SKILL.md` in sync whenever public APIs, CLI flags, or breaking behaviors change.
- **Ask First:**
  - Adding external package dependencies or changing `Package.swift` platform minimums.
  - Modifying public API signatures, Open Enum encoding formats, or CI/CD workflows.
  - Deleting files or changing license, security, or default policy thresholds.
- **Never:**
  - Push or commit directly to `main`.
  - Manually edit version numbers or `CHANGELOG.md` (managed by Release Please).
  - Commit secrets, personal Apple `DEVELOPMENT_TEAM` IDs, or `.build/` artifacts.
  - Disable failing tests (`@Test(.disabled())`) or weaken hysteresis, residency, or privacy assertions.

## Skills & Further Context
Load internal development skills under `.agents/skills/` only when performing their specific workflow:
- `core-survivability-change` — Modifying `JetsamGuardCore` state machines, leases, policies, or public APIs.
- `adapter-and-example-sync` — Updating `JetsamGuardAdapters` platform bridges or `Examples/` iOS apps.

Additional references:
- Public user integration cheatsheet (for external consumers, not repo development): `skills/jetsam-guard/SKILL.md`
- See [CONTRIBUTING.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/CONTRIBUTING.md) and [SECURITY.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/SECURITY.md).
