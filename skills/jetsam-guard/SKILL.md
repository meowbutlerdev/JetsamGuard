---
name: jetsam-guard
description: >
  Integration and usage cheatsheet for JetsamGuard (v1.0+).
  Use when installing JetsamGuard via SwiftPM, wiring ResourceWatchdog with mlx-swift /
  mlx-swift-lm or Apple FoundationModels, configuring FallbackAdvisor or OSLogEventSink,
  or running `jetsam-guard-cli` commands.
  Do not use for modifying JetsamGuard's own source code or unrelated LLM SDK setups.
---

# JetsamGuard Cheatsheet (v1.0+)

## Install & Prerequisites
- **Runtime:** Swift 6.0+, iOS 17+ / macOS 14+ (Apple Silicon recommended)
- **Install (SwiftPM):**
```swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/JetsamGuard.git", from: "1.0.0") // x-release-please-version
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "JetsamGuardCore", package: "JetsamGuard"),
        .product(name: "JetsamGuardAdapters", package: "JetsamGuard"),
    ])
]
```

## Quick Start (Golden Path)
Bridge `mlx-swift`, attach `OSLogEventSink`, and wrap local inference in `withModelLease`:

```swift
import MLX
import JetsamGuardCore
import JetsamGuardAdapters

let mlxBridge = ClosureMLXMemoryController(
    activeMemory: { UInt64(max(0, MLX.Memory.activeMemory)) },
    cacheMemory: { UInt64(max(0, MLX.Memory.cacheMemory)) },
    getCacheLimit: { UInt64(max(0, MLX.Memory.cacheLimit)) },
    setCacheLimit: { MLX.Memory.cacheLimit = Int(min($0, UInt64(Int.max))) },
    clearCache: { MLX.Memory.clearCache() }
)

let watchdog = ResourceWatchdog(
    policy: .recommendedForCurrentDevice(),
    memoryController: mlxBridge,
    telemetry: AppleSystemTelemetryProvider()
)
_ = OSLogEventSink().attach(to: watchdog)
await watchdog.startMonitoring()

let output = try await watchdog.withModelLease(modelHandle) { context in
    let kvPolicy = await watchdog.currentKVCacheRecommendation
    return try await runInference(kvPolicy: kvPolicy, shouldStop: { context.shouldStopGenerating })
}
```

## Core API & CLI Reference

| Symbol / Command | Purpose | Key Options / Notes |
| :--- | :--- | :--- |
| `JetsamGuardPolicy.recommendedForCurrentDevice()` | Auto-tuned device budget | Uses iOS Jetsam ceiling (`os_proc_available_memory + phys_footprint`) or macOS unified memory |
| `watchdog.withModelLease(_:operation:)` | Protected inference lease | `@MainActor`-safe (`#isolation`); auto-evicts LRU idle models, reconciles measured footprint, provides `LeaseContext` |
| `watchdog.recommendRoute(for:candidates:)` | Hybrid route selection | Escalates past `SystemLanguageModel` above `3,276` tokens; enforces `.strictOnDevice` / `requiresOffline` |
| `OSLogEventSink().attach(to:)` | Console/Instruments logging | Streams `watchdog.events` to `os.Logger`; retain or cancel returned `Task` |
| `CrashSnapshotStore` & `MetricKitSurvivabilitySubscriber` | Post-mortem Jetsam diagnostics | Atomically persists `PreCrashSurvivabilitySnapshot` on high-signal events and correlates `MetricKit` memory/crash reports |
| `FoundationModelsBridge` | iOS 26+ SystemLanguageModel bridge | Conditional `#if canImport(FoundationModels)`; feeds live availability into `FallbackAdvisor` |
| `swift run jetsam-guard-cli doctor --json` | Inspect host memory & budgets | Non-interactive; `--json` for machine-readable output (exit `0` on success) |
| `swift run jetsam-guard-cli simulate --scenario <name> --json` | Deterministic survivability sim | Scenarios: `multi-model-20`, `jetsam`, `thermal-spike`, `token-overflow` |

## Common Recipes
- **Cooperative Early-Stop:** Poll `context.shouldStopGenerating` inside your token loop (or observe `context.stopSignal`) so `.emergency` pressure or `.critical` thermals stop generation cleanly and trigger immediate post-lease eviction.
- **Error Handling:** Catch `JetsamGuardError` and inspect `error.code` (e.g., `JG_MEMORY_BUDGET_EXHAUSTED`, `JG_NO_ELIGIBLE_ROUTE`) and `error.remediation` for actionable recovery.
- **Lossless Route Escalation:** Estimate mixed Latin/CJK prompt budgets with `TranscriptTokenEstimator` (or `InferenceRequestDescriptor.estimatingTokens(for:)`), serialize chat history with `PortableTranscriptSnapshot` (`Sendable`, `Codable`), and trim older turns via `snapshot.trimmed(toMaxTokens:)` while preserving system prompts that fit within the budget (check `didTruncateSystemMessages` before handing off).

## Pitfalls & Anti-Patterns (Read Before Writing Code)
- **Do NOT** unload a model while `activeLeaseCount > 0` — **Use** `withModelLease` so eviction is deferred until inference exits.
- **Do NOT** cast `MLX.Memory` `Int` values directly to `UInt64(...)` without clamping — **Use** `UInt64(max(0, ...))` and `Int(min($0, UInt64(Int.max)))`.
- **Do NOT** override `.strictOnDevice` or `requiresOffline` to call a cloud API — handle `JetsamGuardError.noEligibleRoute` in UI instead.
- **Gotcha:** On physical iPhones running `mlx-swift`, disable Metal API Validation in your Xcode scheme (`enableGPUValidationMode = "1"`) to avoid the known `mlx-swift #504` debug assertion.

## Verify Integration
Run this to confirm the package builds and host telemetry works:

```bash
swift run jetsam-guard-cli doctor --json
```
