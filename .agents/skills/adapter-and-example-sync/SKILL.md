---
name: adapter-and-example-sync
description: >
  Guide for adding or updating platform adapters in JetsamGuardAdapters or syncing
  changes into Examples/JetsamGuardDemoApp and Examples/JetsamGuardMLXApp.
  Use when editing Sources/JetsamGuardAdapters/ or Examples/.
  Do not use for core state machine changes in JetsamGuardCore or external user setup.
---

# Adapter & Example App Sync Workflow

## Goal
Keep `JetsamGuardAdapters` cross-version safe (iOS 17+ / macOS 14+) and ensure both iOS example apps reflect current public APIs without leaking personal Xcode signing metadata.

## Prerequisites
- Read `Sources/JetsamGuardAdapters/AppleSystemTelemetryProvider.swift` and `Sources/JetsamGuardAdapters/FoundationModelsBridge.swift` for conditional compilation patterns.
- Read `Examples/JetsamGuardMLXApp/Sources/MLXDemoViewModel.swift` for canonical `LeaseContext` and `OSLogEventSink` wiring.

## Workflow
1. **Guard Platform & SDK Imports:**
   - Wrap platform-specific code in `#if canImport(UIKit)`, `#if canImport(AppKit)`, `#if canImport(os)`, or `#if canImport(FoundationModels)` with `@available(...)` checks so iOS 17–18 and macOS 14–15 builds never fail.
   - Use safe integer clamping (`UInt64(max(0, value))` and `Int(min(value, UInt64(Int.max)))`) when bridging Darwin or MLX `Int` memory counters.
2. **Use Structured Cleanup in Examples:**
   - Never use `defer { Task { ... } }` for async actor cleanup; use structured `do { ... cleanup; return } catch { cleanup; throw error }` instead.
   - Keep `OSLogEventSink` and `JetsamGuardEvent` switch statements exhaustive across both example apps whenever new event cases are added.
3. **Check Xcode Project Hygiene:**
   - Ensure `DEVELOPMENT_TEAM = "";` in both `Examples/*/project.pbxproj` files so personal Apple Developer Team IDs are never committed.
   - Keep `enableGPUValidationMode = "1"` in `JetsamGuardMLXApp`'s scheme to avoid the known `mlx-swift #504` debug Metal assertion on physical iPhones.

## Constraints
- Never add third-party SwiftPM dependencies to root `Package.swift` (keep `mlx-swift-lm` isolated inside `Examples/JetsamGuardMLXApp`).
- Never hardcode personal bundle IDs or team IDs in `Examples/`.

## Verification Checklist
- [ ] `swift build` and `swift test` pass with **0 warnings** in Swift 6 mode.
- [ ] Grep `DEVELOPMENT_TEAM` in `Examples/` shows only empty strings (`""`).
- [ ] Grep `defer { Task` in `Examples/` returns 0 matches.
- [ ] `swift run jetsam-guard-cli doctor --json` succeeds on macOS.
