import Foundation
import Testing
@testable import JetsamGuardCore

@Suite("Thermal & Lifecycle Governance Tests")
struct ThermalAndLifecycleTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    @Test("Thermal .serious restricts concurrency to 1 and recommends quantized KV cache; .critical blocks local MLX")
    func thermalSeriousAndCriticalGovernance() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 4 * gib,
            maxConcurrentInferencesNominal: 2,
            maxConcurrentInferencesThermalSerious: 1,
            rejectLocalMLXOnThermalCritical: true,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 5 * gib,
                thermalLevel: .nominal
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        #expect(await watchdog.currentMaxConcurrentInferences == 2)
        #expect(await watchdog.currentKVCacheRecommendation == .unbounded)

        // Transition to .serious thermal state.
        await watchdog.handleThermalStateChange(.serious)
        #expect(await watchdog.currentMaxConcurrentInferences == 1)
        #expect(await watchdog.currentKVCacheRecommendation == .quantized(bits: 4))

        let modelA = FakeManagedModel(modelID: "model-a", estimatedMemoryBytes: 1 * gib)
        let modelB = FakeManagedModel(modelID: "model-b", estimatedMemoryBytes: 1 * gib)

        // While modelA holds the single slot under .serious thermals, a second concurrent lease must be rejected.
        try await watchdog.withModelLease(modelA) {
            do {
                _ = try await watchdog.withModelLease(modelB) { "blocked" }
                Issue.record("Expected concurrencyLimitReached under .serious thermal state")
            } catch let error as JetsamGuardError {
                #expect(error.code == "JG_CONCURRENCY_LIMIT_REACHED")
                if case let .concurrencyLimitReached(active, limit, level) = error {
                    #expect(active == 1)
                    #expect(limit == 1)
                    #expect(level == .serious)
                } else {
                    Issue.record("Unexpected error case: \(error)")
                }
            }
        }

        // Transition to .critical thermal state -> new local MLX inference blocked with .thermalThrottled.
        await watchdog.handleThermalStateChange(.critical)
        #expect(await watchdog.currentKVCacheRecommendation == .suspendLocal)

        do {
            _ = try await watchdog.withModelLease(modelB) { "blocked" }
            Issue.record("Expected thermalThrottled under .critical thermal state")
        } catch let error as JetsamGuardError {
            #expect(error.code == "JG_THERMAL_THROTTLED")
            if case let .thermalThrottled(level, modelID) = error {
                #expect(level == .critical)
                #expect(modelID == "model-b")
            } else {
                Issue.record("Unexpected error case: \(error)")
            }
        }
    }

    @Test("Entering background immediately clears cache and unloads idle models while protecting active leases")
    func backgroundCleanupEvictsIdleModelsAndClearsCache() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 4 * gib,
            clearCacheOnBackground: true,
            unloadIdleModelsOnBackground: true,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(cacheMemoryBytes: 256 * mib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 5 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let idleModel = FakeManagedModel(modelID: "idle-bg-model", estimatedMemoryBytes: 1 * gib)
        let activeModel = FakeManagedModel(modelID: "active-bg-model", estimatedMemoryBytes: 1 * gib)

        _ = try await watchdog.withModelLease(idleModel) { true }

        try await watchdog.withModelLease(activeModel) {
            await watchdog.handleEnterBackground()

            #expect(await watchdog.isInBackground == true)
            #expect(await idleModel.unloadCount == 1)
            #expect(await activeModel.unloadCount == 0)
            #expect(await memory.clearCacheCallCount >= 1)
            #expect(await memory.currentCacheMemoryBytes() == 0)
        }
    }

    @Test("Idle models are automatically unloaded after idleUnloadIntervalSeconds elapses")
    func idleModelAutoUnloadAfterTimeout() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 4 * gib,
            idleUnloadIntervalSeconds: 120.0,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(cacheMemoryBytes: 128 * mib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 5 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let t0 = Date(timeIntervalSince1970: 50_000)
        let model = FakeManagedModel(modelID: "idle-timeout-model", estimatedMemoryBytes: 1 * gib)

        let token = try await watchdog.acquireLease(for: model, at: t0)
        await watchdog.releaseLease(token, at: t0)

        // At t0 + 60s (< 120s): still resident.
        let evictedEarly = await watchdog.sweepIdleModels(at: t0.addingTimeInterval(60))
        #expect(evictedEarly.isEmpty)
        #expect(await model.unloadCount == 0)
        #expect(await watchdog.totalResidentModelBytes == 1 * gib)

        // At t0 + 121s (>= 120s): automatically unloaded and cache cleared.
        let evictedLate = await watchdog.sweepIdleModels(at: t0.addingTimeInterval(121))
        #expect(evictedLate == ["idle-timeout-model"])
        #expect(await model.unloadCount == 1)
        #expect(await watchdog.totalResidentModelBytes == 0)
        #expect(await memory.clearCacheCallCount >= 1)
    }
}
