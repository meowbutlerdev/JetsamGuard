# ``JetsamGuardCore``

Zero-dependency Swift 6 runtime survivability core for on-device LLMs on Apple Silicon (iOS 17+ / macOS 14+).

## Overview

`JetsamGuardCore` provides the platform-independent survivability engine behind `JetsamGuard`. It depends only on `Foundation` and compiles cleanly in Swift 6 Strict Concurrency mode with zero warnings.

Pair `JetsamGuardCore` with `JetsamGuardAdapters` to defend Apple `FoundationModels`, `AnyLanguageModel`, and `mlx-swift` / `mlx-swift-lm` workloads against:

- **Jetsam OOM kills** from unbounded KV caches and Metal wired memory growth.
- **Sequential multi-model load crashes** via LRU residency budgets and `unload()`-before-`clearCache()` Metal reclamation.
- **Mid-inference model destruction** via active lease protection (`withModelLease`) and deferred eviction on release.
- **Thermal throttling stalls** and background Jetsam evictions.
- **`SystemLanguageModel` 4,096-token overflows** via deterministic hybrid routing and lossless transcript handoff.

```swift
import JetsamGuardCore
import JetsamGuardAdapters

let watchdog = ResourceWatchdog(
    policy: .recommendedForCurrentDevice(),
    memoryController: NoOpMemoryController(),
    telemetry: AppleSystemTelemetryProvider()
)
await watchdog.startMonitoring()

let output = try await watchdog.withModelLease(localModelHandle) { context in
    let kvPolicy = await watchdog.currentKVCacheRecommendation
    return try await runInference(kvPolicy: kvPolicy, shouldStop: { context.shouldStopGenerating })
}
```

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:SurvivabilityInvariants>
- <doc:CLIUsage>

### Runtime Watchdog and Leases

- ``ResourceWatchdog``
- ``WatchdogStateSnapshot``
- ``ModelLeaseToken``
- ``LeaseContext``
- ``LeaseStopReason``
- ``ManagedModelHandle``

### Policy and Pressure Governance

- ``JetsamGuardPolicy``
- ``DevicePlatformClass``
- ``DeviceBudget``
- ``BudgetCalculator``
- ``PressureLevel``
- ``ThermalLevel``
- ``OSMemoryPressureSignal``
- ``KVCacheRecommendation``
- ``HysteresisController``

### Hybrid Fallback and Transcript Handoff

- ``FallbackAdvisor``
- ``InferenceRoute``
- ``InferenceRequestDescriptor``
- ``RouteDecision``
- ``PrivacyClass``
- ``PortableTranscriptSnapshot``
- ``PortableTranscriptMessage``
- ``TranscriptTokenEstimator``
- ``TranscriptTrimmingResult``

### Telemetry, Residency, and Errors

- ``SystemTelemetryProvider``
- ``SystemTelemetrySnapshot``
- ``TelemetryEvent``
- ``MemoryController``
- ``ModelResidencyRegistry``
- ``JetsamGuardEvent``
- ``JetsamGuardError``
- ``RouteRejection``
- ``RouteRejectionReason``
