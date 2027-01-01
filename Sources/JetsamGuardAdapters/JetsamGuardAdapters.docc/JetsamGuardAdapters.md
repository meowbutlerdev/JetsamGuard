# ``JetsamGuardAdapters``

Apple platform telemetry, MLX memory bridge, `os.Logger` event sink, post-mortem MetricKit crash snapshot correlation, and conditional `FoundationModels` availability adapters for `JetsamGuardCore`.

## Overview

`JetsamGuardAdapters` isolates all Apple OS and framework integrations outside the zero-dependency `JetsamGuardCore` module.

- Use ``AppleSystemTelemetryProvider`` to read per-process `phys_footprint`, iOS `os_proc_available_memory`, OS memory pressure signals, thermal state, and app lifecycle notifications.
- Use ``ClosureMLXMemoryController`` to bridge `MLX.Memory` without forcing a compile-time dependency on `mlx-swift`, or ``NoOpMemoryController`` for non-MLX workloads and tests.
- Use ``OSLogEventSink`` to forward structured `JetsamGuardEvent` streams into `os.Logger` for Console and Instruments.
- Use ``CrashSnapshotStore`` and ``MetricKitSurvivabilitySubscriber`` to persist atomic ``PreCrashSurvivabilitySnapshot`` records across launches and correlate `MetricKit` memory and crash diagnostics.
- Use ``FoundationModelsBridge`` (compiled conditionally via `#if canImport(FoundationModels)`) to report live `SystemLanguageModel` availability into `FallbackAdvisor`.

## Topics

### Apple Platform Telemetry

- ``AppleSystemTelemetryProvider``

### MLX Memory Bridges

- ``ClosureMLXMemoryController``
- ``NoOpMemoryController``

### Foundation Models and Observability

- ``FoundationModelsBridge``
- ``SystemModelAvailability``
- ``OSLogEventSink``

### Post-Mortem Snapshots and MetricKit Diagnostics

- ``PreCrashSurvivabilitySnapshot``
- ``CrashSnapshotStore``
- ``MetricKitDiagnosticReport``
- ``MetricKitSurvivabilitySubscriber``
