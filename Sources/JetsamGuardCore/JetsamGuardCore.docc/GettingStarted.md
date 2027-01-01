# Getting Started with JetsamGuard

Add `JetsamGuard` to your Swift package, bridge `mlx-swift` memory telemetry, and guard on-device LLM inference with active model leases.

## Requirements

- **Swift:** 6.0+ (Swift 6 language mode with strict concurrency)
- **Platforms:** iOS 17.0+ or macOS 14.0+ (Apple Silicon recommended)
- **Dependencies:** `JetsamGuardCore` imports only `Foundation` and introduces zero external package dependencies.

## Add the Package Dependency

Add `JetsamGuard` to your `Package.swift` and link `JetsamGuardCore` (and `JetsamGuardAdapters` for Apple platform telemetry and bridges) to your target:

```swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/JetsamGuard.git", from: "1.0.0") // x-release-please-version
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "JetsamGuardCore", package: "JetsamGuard"),
            .product(name: "JetsamGuardAdapters", package: "JetsamGuard"),
            // Add `MLX` from `mlx-swift` separately if you use the MLX bridge example below.
        ]
    )
]
```

> Note: `JetsamGuardAdapters` intentionally does not depend on `mlx-swift`. To compile the `import MLX` bridge example below, add the `mlx-swift` package and link its `MLX` product to your target.

## Wire `ResourceWatchdog` with `mlx-swift`

Create a `ClosureMLXMemoryController` from `JetsamGuardAdapters`, start monitoring with ``ResourceWatchdog``, and wrap local inference inside `withModelLease`:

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

let output = try await watchdog.withModelLease(localModelHandle) { context in
    let kvPolicy = await watchdog.currentKVCacheRecommendation
    return try await runLocalInference(
        kvPolicy: kvPolicy,
        shouldStop: { context.shouldStopGenerating }
    )
}
```

> Tip: When running `mlx-swift` on physical iPhones from Xcode, disable Metal API Validation (`enableGPUValidationMode = "1"`) in your scheme to avoid the known debug-only Metal assertion (`mlx-swift #504`).

## Deterministic Hybrid Routing

Use ``ResourceWatchdog/recommendRoute(for:candidates:at:)`` (backed by ``FallbackAdvisor``) to route requests safely across Apple `SystemLanguageModel`, local MLX models, and optional cloud fallback while respecting ``PrivacyClass/strictOnDevice`` and offline constraints. Estimate mixed Latin/CJK prompt budgets with ``TranscriptTokenEstimator``, serialize conversation state with ``PortableTranscriptSnapshot``, and trim older turns via `trimmed(toMaxTokens:)` while preserving system prompts that fit within the budget (check ``TranscriptTrimmingResult/didTruncateSystemMessages`` before handing off).
