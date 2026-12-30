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
- Models with active leases (`withModelLease`) are never forcibly destroyed mid-inference; instead, they are marked for deferred eviction and unloaded immediately when their final lease exits.
- During `.emergency` pressure or `.critical` thermals, ``LeaseContext`` signals cooperative early-stop via `shouldStopGenerating` and `stopSignal`.

## 3. Thermal and Lifecycle Governance

- ``ThermalLevel/serious`` caps local concurrency to `1` and recommends quantized KV caching.
- ``ThermalLevel/critical`` blocks new local MLX workloads and signals fallback routing.
- Entering the background immediately unloads idle models and clears caches; idle models also auto-unload after `idleUnloadIntervalSeconds` (default `120s`).

## 4. Deterministic Hybrid Fallback and Privacy Gate

``FallbackAdvisor`` escalates requests past `SystemLanguageModel` above `80%` of the 4,096-token window (`3,276` tokens) and rejects local MLX candidates that exceed `maxResidentModelBytes` or violate current pressure/thermal state. Requests marked ``PrivacyClass/strictOnDevice`` or `requiresOffline` never route to cloud APIs and fail deterministically with ``JetsamGuardError``.

## 5. Self-Healing Errors and Structured Telemetry

Every ``JetsamGuardError`` carries a stable machine-readable `code`, measured and limit byte counts when applicable, and actionable `remediation` guidance. All pressure, thermal, lease, eviction, and routing transitions stream as structured ``JetsamGuardEvent`` values over `watchdog.events`.
