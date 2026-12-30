# Five Core Survivability Invariants

How `JetsamGuard` prevents OOM Jetsam kills, multi-model load crashes, thermal stalls, and context overflows on Apple Silicon.

## Overview

`JetsamGuardCore` enforces five runtime invariants designed around real iOS and macOS memory behavior rather than static heuristics.

## 1. Four-Tier Memory Pressure and Hysteresis

Pressure levels (``PressureLevel/nominal`` → ``PressureLevel/elevated`` → ``PressureLevel/critical`` → ``PressureLevel/emergency``) are computed against the real per-process iOS Jetsam ceiling (`os_proc_available_memory + phys_footprint`) on iOS and unified memory budgets on macOS.

- **Immediate escalation:** Rising pressure scales the Metal cache limit progressively (`100%` → `50%` → `64 MiB` → `0`) and degrades ``KVCacheRecommendation`` (`.unbounded` → `.quantized(bits: 4)` → `.rotating(maxTokens: 2048)` → `.suspendLocal`).
- **Unload before cache clear:** `JetsamGuard` always unloads evicted models before calling `clearCache()`, ensuring freed `MLXArray` buffers drain out of `MLX.Memory.cacheMemory` instead of lingering as wired memory.
- **Sustained cooldown:** De-escalation requires sustained headroom tracked by ``HysteresisController`` (default `5s`) to prevent rapid oscillation.

## 2. LRU Residency Budget and Active Lease Protection

``ModelResidencyRegistry`` tracks resident models against `maxResidentModelBytes` and reconciles measured footprint changes.

- Before loading a new model, idle models are evicted in LRU order to make room.
- Models with active leases (`withModelLease`) are never forcibly destroyed mid-inference. During `.critical` or `.emergency` memory pressure, active models are marked for deferred eviction and unloaded immediately when their final lease exits; by contrast, background cleanup evicts only idle models and leaves active models unmarked so they remain resident on release.
- During `.emergency` pressure—or during `.critical` thermals when `rejectLocalMLXOnThermalCritical` is enabled (default `true`)—``LeaseContext`` signals cooperative early-stop via `shouldStopGenerating` and `stopSignal`.

## 3. Thermal and Lifecycle Governance

- By default, ``ThermalLevel/serious`` caps local concurrency to `1` (configurable via `JetsamGuardPolicy.maxConcurrentInferencesThermalSerious`) and recommends quantized KV caching.
- By default, ``ThermalLevel/critical`` blocks new local MLX workloads, signals fallback routing, and requests cooperative early-stop on active leases (controlled by `JetsamGuardPolicy.rejectLocalMLXOnThermalCritical`, default `true`).
- Entering the background immediately unloads idle models (when `unloadIdleModelsOnBackground` is enabled) and clears caches while leaving active leases unmarked; idle models also auto-unload after `idleUnloadIntervalSeconds` (default `120s`).

## 4. Deterministic Hybrid Fallback and Privacy Gate

``FallbackAdvisor`` escalates requests past `SystemLanguageModel` above `80%` of the 4,096-token window (`3,276` tokens) and rejects local MLX candidates that exceed `maxResidentModelBytes` or violate current pressure/thermal state. Requests marked ``PrivacyClass/strictOnDevice`` or `requiresOffline` never route to cloud APIs and fail deterministically with ``JetsamGuardError``.

## 5. Self-Healing Errors and Structured Telemetry

Every ``JetsamGuardError`` carries a stable machine-readable `code`, measured and limit byte counts when applicable, and actionable `remediation` guidance. Pressure, thermal, eviction, fallback routing, cooperative lease early-stop, and deferred-eviction transitions stream as structured ``JetsamGuardEvent`` values over `watchdog.events` (normal lease acquisition and release update internal state without emitting events).
