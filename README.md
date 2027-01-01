<div align="center">

  <h1>JetsamGuard</h1>

  <p>Lightweight Swift 6 runtime survivability middleware for on-device LLMs on Apple Silicon (iOS 17+ / macOS 14+).</p>

  <p>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/releases"><img src="https://img.shields.io/github/v/release/meowbutlerdev/JetsamGuard?style=flat" alt="Release" /></a>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/actions"><img src="https://img.shields.io/github/actions/workflow/status/meowbutlerdev/JetsamGuard/ci.yml?style=flat" alt="Build Status" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FJetsamGuard%2Fbadge%3Ftype%3Dswift-versions" alt="Swift Versions" /></a>
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmeowbutlerdev%2FJetsamGuard%2Fbadge%3Ftype%3Dplatforms" alt="Platforms" /></a>
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/LICENSE"><img src="https://img.shields.io/github/license/meowbutlerdev/JetsamGuard?style=flat" alt="License" /></a>
  </p>

  <p>
    <a href="https://github.com/meowbutlerdev/JetsamGuard#quick-start">Quick Start</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard#usage">Usage</a> ·
    <a href="https://swiftpackageindex.com/meowbutlerdev/JetsamGuard/documentation">Documentation</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard/issues">Issues</a> ·
    <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/CHANGELOG.md">Changelog</a>
  </p>

   <p>
    <strong>English</strong> · <a href="https://github.com/meowbutlerdev/JetsamGuard/blob/main/README.ko.md">한국어</a>
  </p>

</div>

`JetsamGuard` sits directly beside Apple `FoundationModels`, `AnyLanguageModel`, and `mlx-swift` / `mlx-swift-lm` to prevent:
- **Jetsam OOM kills** from unbounded KV caches and Metal wired memory growth
- **Sequential multi-model load crashes** (e.g., `mlx-swift-lm #498`) via LRU residency budgets and unload-then-clearCache Metal reclamation
- **Mid-inference model destruction** via active lease protection and deferred eviction on release
- **Thermal throttling stalls** (`.serious` / `.critical`) and background Jetsam evictions
- **`SystemLanguageModel` 4,096-token overflows** via deterministic hybrid routing and lossless transcript handoff

It is **not** another LLM wrapper or prompt framework. `JetsamGuardCore` has **zero external dependencies** and compiles cleanly in **Swift 6 Strict Concurrency** mode with zero warnings.

---

## Real Hardware Verification (iPhone 14 Pro)

Verified on a physical **iPhone 14 Pro** (6 GB physical RAM / `5.53 GiB` reported, `~3.00 GiB` effective iOS Jetsam ceiling, `maxResidentModelBytes = 1.66 GiB`, `baselineCacheLimit = 271.8 MiB`) running real 4-bit LLMs via `mlx-swift-lm` 3.x:

### 1. 3-Model Sequential Switch Without Restart (`mlx-swift-lm #498`)

Single uninterrupted session (`7.7s` total) loading **Qwen 2.5 0.5B → Llama 3.2 1B → Gemma 3 1B QAT** sequentially:

| Step | Model (4-bit MLX)            | `phys_footprint`                  | `MLX activeMemory` | `MLX cacheMemory` | Resident Models |
| ---- | ---------------------------- | --------------------------------- | ------------------ | ----------------- | --------------- |
| 1/3  | `Qwen2.5-0.5B-Instruct-4bit` | `378.0 MiB`                       | `268.1 MiB`        | `6.7 MiB`         | 1 (`550.0 MiB`) |
| 2/3  | `Llama-3.2-1B-Instruct-4bit` | `1.07 GiB`                        | `931.2 MiB`        | `11.6 MiB`        | 2 (`1.46 GiB`)  |
| 3/3  | `gemma-3-1b-it-qat-4bit`     | `899.6 MiB` (`852.3 MiB` settled) | `701.8 MiB`        | `16.1 MiB`        | 1 (`900.0 MiB`) |

- Before loading Gemma 3 1B, `ensureBudget` automatically LRU-evicted Qwen + Llama and called `MLX.Memory.clearCache()`, reclaiming **`272.0 MiB`** of Metal cache buffers before allocating Gemma.
- **Peak `phys_footprint`: `1.07 GiB`** (~35% of the ~3.00 GiB iOS Jetsam ceiling), `Pressure: nominal` throughout, **`2.17 GiB (72%)`** headroom remaining.

### 2. Live OS Memory Warning Eviction (`UIApplication.didReceiveMemoryWarning`)

Because `mlx-swift` moves freed `MLXArray` buffers into `MLX.Memory.cacheMemory` when `ModelContainer` is released, `JetsamGuard` always executes `unload()` **before** `clearCache()`:

| Model | `MLX.Memory.cacheMemory` After Eviction | Reclaimed Metal Cache | Post-Eviction `phys_footprint` | Post-Eviction Headroom |
| --- | --- | --- | --- | --- |
| `Qwen2.5-0.5B-Instruct-4bit` | **`0.0 MiB`** | `71.7 MiB` | `87.4 MiB` | `2.91 GiB` (`97%`) |
| `Llama-3.2-1B-Instruct-4bit` | **`0.0 MiB`** | `141.3 MiB` | `98.0 MiB` | `2.90 GiB` (`96%`) |
| `gemma-3-1b-it-qat-4bit` | **`0.0 MiB`** | `160.3 MiB` | `132.6 MiB` | `2.87 GiB` (`95%`) |

### 3. Automated Real-Buffer Survivability Suite (`JetsamGuardDemoApp`)

- **5/5 PASS** on iPhone 14 Pro:
  1. Per-process iOS Jetsam ceiling telemetry (`os_proc_available_memory + phys_footprint` ≈ `3.00 GiB`)
  2. `6 × 512 MiB` sequential physical buffer loads (`peakFootprint = 1.71 GiB`, `peakResident = 1.50 GiB / 1.66 GiB`, `3` LRU evictions)
  3. Active inference lease protected during OS Memory Warning (`protectedMidInference = true`, `pendingEviction = true`, `evictedOnRelease = true`)
  4. `FallbackAdvisor` 4,000-token overflow routing (`standard -> cloud_api`, `strictOnDevice -> JG_NO_ELIGIBLE_ROUTE`, `noCloudLeak = true`)
  5. 5-second hysteresis recovery (`critical -> nominal`, `cacheLimit` restored to `271.8 MiB`)

---

## Architecture

| Target / Example | Dependencies | Responsibility |
| --- | --- | --- |
| `JetsamGuardCore` | **None** | 4-level pressure state machine, hysteresis, `ModelResidencyRegistry` (with measured residency reconciliation), `ResourceWatchdog`, cooperative early-stop `LeaseContext`, `FallbackAdvisor`, `PortableTranscriptSnapshot` & `TranscriptTokenEstimator`, structured errors & `AsyncStream` events |
| `JetsamGuardAdapters` | `JetsamGuardCore` | `AppleSystemTelemetryProvider`, `ClosureMLXMemoryController`, `OSLogEventSink`, `CrashSnapshotStore` & `MetricKitSurvivabilitySubscriber`, and conditional `FoundationModelsBridge` (`#if canImport(FoundationModels)`) |
| `JetsamGuardCLI` | `JetsamGuardCore`, `JetsamGuardAdapters` | `jetsam-guard-cli doctor [--json]` and `jetsam-guard-cli simulate --scenario ... [--json]` |
| `Examples/JetsamGuardDemoApp` | Local `JetsamGuard` | Real iOS physical/Metal buffer stress & 5-check automated survivability suite |
| `Examples/JetsamGuardMLXApp` | Local `JetsamGuard` + `mlx-swift-lm` 3.x | Real on-device MLX LLM inference (Qwen / Llama / Gemma), OS memory warning eviction, and 3-model sequential switch test |

---

## Installation

### Swift Package Manager

Add `JetsamGuard` to your `Package.swift` (or via Xcode → **Add Package Dependencies**):

```swift
dependencies: [
    .package(url: "https://github.com/meowbutlerdev/JetsamGuard.git", from: "1.0.0") // x-release-please-version
]
```

> **Note:** In SPM, `from: "1.0.0"` resolves to the latest compatible `1.x` release (`1.0.0 ..< 2.0.0`). The version above is automatically updated by `release-please` on each release.

Then add `JetsamGuardCore` and `JetsamGuardAdapters` to your target dependencies.

### From Source

```bash
git clone https://github.com/meowbutlerdev/JetsamGuard.git
cd JetsamGuard
swift build
swift test
```

---

## Quick Start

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

// @MainActor-safe via Swift 6 `#isolation` inheritance
// Optional `context` enables cooperative early-stop on `.emergency` pressure
let output = try await watchdog.withModelLease(localModelHandle) { context in
    let kvPolicy = await watchdog.currentKVCacheRecommendation
    return try await runLocalInference(kvPolicy: kvPolicy, shouldStop: { context.shouldStopGenerating })
}
```

---

## 5 Core Survivability Invariants

1. **4-Tier Memory Pressure & Hysteresis**: Immediate escalation (`.nominal -> .elevated -> .critical -> .emergency`) computed against the real per-process iOS Jetsam ceiling (`os_proc_available_memory + phys_footprint`) rather than raw physical RAM. Progressively scales `cacheLimit` (`100% -> 50% -> 64 MiB -> 0`), runs `unload()` before `clearCache()` so freed Metal buffers drain to `0 MiB`, and degrades KV policy (`.unbounded -> .quantized(bits: 4) -> .rotating(maxTokens: 2048) -> .suspendLocal`). De-escalation requires a sustained cooldown (default `5s`) to eliminate flapping.
2. **LRU Residency Budget & Active Lease Protection**: `withModelLease` auto-evicts oldest idle models before exceeding `maxResidentModelBytes`. Active models (`activeLeaseCount > 0`) are never forcibly unloaded mid-inference; they are marked `pendingEviction` and unloaded + cache-cleared immediately when their final lease exits.
3. **Thermal & Lifecycle Governance**: `.serious` thermals cap concurrency to `1` and require quantized KV cache; `.critical` thermals block new local MLX workloads and signal fallback. Entering background immediately unloads idle models and clears cache; idle models auto-unload after `idleUnloadIntervalSeconds` (default `120s`).
4. **Deterministic Hybrid Fallback**: Automatically escalates past `SystemLanguageModel` above `80%` of 4,096 tokens (`3,276` tokens), rejects local MLX routes exceeding `maxResidentModelBytes` or during `.emergency` pressure / `.critical` thermals, and strictly enforces `.strictOnDevice` / `requiresOffline` so data never leaks to cloud APIs.
5. **Self-Healing Errors & Telemetry**: Every `JetsamGuardError` includes a stable `code`, measured/limit bytes, and actionable `remediation`. All state transitions emit structured `JetsamGuardEvent` values over `watchdog.events`.

---

## Example iOS Apps

- **`Examples/JetsamGuardDemoApp`**: Standalone iOS app with zero external downloads. Exercises real physical memory allocation, active lease protection, fallback routing, and hysteresis recovery.
- **`Examples/JetsamGuardMLXApp`**: Real `mlx-swift-lm` 3.x iOS app with Qwen 2.5 0.5B, Llama 3.2 1B, and Gemma 3 1B QAT presets, live `MLX.Memory` telemetry, OS memory warning trigger, and 1-tap 3-model sequential switch test.
  - *Note*: The included Xcode scheme disables Metal API Validation (`enableGPUValidationMode = "1"`) to avoid the known `mlx-swift` debug-only Metal assertion (`mlx-swift #504`) on physical iPhones.

---

## Usage

### CLI

```bash
# Inspect current Mac unified memory, phys_footprint, thermal state, and safe MLX budgets
swift run jetsam-guard-cli doctor --json

# Run deterministic survivability simulations
swift run jetsam-guard-cli simulate --scenario multi-model-20 --json
swift run jetsam-guard-cli simulate --scenario jetsam --json
swift run jetsam-guard-cli simulate --scenario thermal-spike --json
swift run jetsam-guard-cli simulate --scenario token-overflow --json
```

---

## Build & Test

```bash
swift build
swift test
```

All **51 Swift Testing tests across 8 suites** pass in `< 0.1s` with **0 warnings** in Swift 6 mode.

---

## License

Licensed under the [MIT License](https://github.com/meowbutlerdev/JetsamGuard/blob/main/LICENSE).

See [CONTRIBUTING.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/CONTRIBUTING.md), [CODE_OF_CONDUCT.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/CODE_OF_CONDUCT.md), and [SECURITY.md](https://github.com/meowbutlerdev/JetsamGuard/blob/main/SECURITY.md) for contribution guidelines, community standards, and security policies.
