import Foundation
import Testing
@testable import JetsamGuardCore

@Suite("Model Eviction & Admission Control Tests")
struct ModelEvictionAndAdmissionTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    @Test("Sequential loading of 20 multi-GB models (mlx-swift-lm #498) auto-evicts LRU idle models and never exceeds budget")
    func sequentialLoadOf20ModelsNeverExceedsResidencyBudget() async throws {
        // Budget allows at most 4 GiB resident; each model is 1.5 GiB -> at most 2 models fit concurrently.
        let policy = JetsamGuardPolicy(
            platform: .macOS,
            baselineCacheLimitBytes: 1 * gib,
            maxResidentModelBytes: 4 * gib,
            idleUnloadIntervalSeconds: 0,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(initialCacheLimitBytes: 1 * gib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 16 * gib,
                availableHeadroomBytes: 10 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        var models: [FakeManagedModel] = []
        let baseTime = Date(timeIntervalSince1970: 10_000)

        for idx in 0..<20 {
            let model = FakeManagedModel(
                modelID: "mlx-model-\(idx)",
                estimatedMemoryBytes: 1_536 * mib // 1.5 GiB
            )
            models.append(model)

            let output = try await watchdog.withModelLease(
                model,
                at: baseTime.addingTimeInterval(Double(idx))
            ) {
                let resident = await watchdog.totalResidentModelBytes
                #expect(resident <= policy.maxResidentModelBytes)
                return "ok-\(idx)"
            }
            #expect(output == "ok-\(idx)")

            let residentAfter = await watchdog.totalResidentModelBytes
            #expect(residentAfter <= policy.maxResidentModelBytes)
        }

        // Only the last 2 models (18, 19) should remain resident (3.0 GiB <= 4.0 GiB).
        let finalResidentIDs = await watchdog.residentModelIDs
        #expect(finalResidentIDs == ["mlx-model-18", "mlx-model-19"])

        // The first 18 models must have been cleanly unloaded exactly once each.
        for idx in 0..<18 {
            let unloadCount = await models[idx].unloadCount
            let isLoaded = await models[idx].isLoaded
            #expect(unloadCount == 1)
            #expect(!isLoaded)
        }
        // Cache must have been cleared during LRU evictions.
        let clearCount = await memory.clearCacheCallCount
        #expect(clearCount >= 18)
    }

    @Test("Active inference lease is protected during critical pressure and evicted immediately upon lease release")
    func activeLeaseIsProtectedAndEvictedUponRelease() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            baselineCacheLimitBytes: 512 * mib,
            criticalCacheLimitBytes: 64 * mib,
            maxResidentModelBytes: 4 * gib,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(initialCacheLimitBytes: 512 * mib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 5 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let idleModel = FakeManagedModel(modelID: "idle-small-model", estimatedMemoryBytes: 1 * gib)
        let activeModel = FakeManagedModel(modelID: "active-inference-model", estimatedMemoryBytes: 2 * gib)

        // Load idleModel first and release its lease so it stays resident & idle.
        _ = try await watchdog.withModelLease(idleModel) { true }
        #expect(await watchdog.residentModelIDs == ["idle-small-model"])

        // Start active inference on activeModel; inject .critical pressure mid-inference.
        let result = try await watchdog.withModelLease(activeModel) {
            await activeModel.setInUse(true)
            let criticalSnapshot = SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 1_200 * mib, // 15% headroom -> .critical
                osPressureSignal: .critical
            )
            await watchdog.evaluateSnapshot(criticalSnapshot)

            // Invariant: idle model MUST be evicted immediately, active model MUST NOT be unloaded mid-inference!
            #expect(await idleModel.unloadCount == 1)
            #expect(await activeModel.unloadCount == 0)
            #expect(await activeModel.isLoaded == true)
            #expect(await watchdog.isPendingEviction(modelID: "active-inference-model") == true)
            #expect(await memory.currentCacheLimitBytes() == 64 * mib)

            await activeModel.setInUse(false)
            return "inference-complete"
        }

        #expect(result == "inference-complete")

        // Immediately after withModelLease exits, pendingEviction MUST have executed unload() + clearCache().
        #expect(await activeModel.unloadCount == 1)
        #expect(await activeModel.isLoaded == false)
        #expect(await watchdog.totalResidentModelBytes == 0)
        #expect(await memory.clearCacheCallCount >= 2)
    }

    @Test("Emergency pressure rejects new local model admission with memoryBudgetExhausted")
    func emergencyPressureRejectsAdmission() async {
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 8 * gib)
        let memory = SimulatedMemoryController(initialCacheLimitBytes: policy.baselineCacheLimitBytes)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 200 * mib // < 256 MiB absolute emergency floor
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        #expect(await watchdog.currentPressureLevel == .emergency)
        #expect(await memory.currentCacheLimitBytes() == 0)

        let model = FakeManagedModel(modelID: "llama-3b-4bit", estimatedMemoryBytes: 2 * gib)

        do {
            _ = try await watchdog.withModelLease(model) { "should-not-run" }
            Issue.record("Expected memoryBudgetExhausted error in emergency pressure")
        } catch let error as JetsamGuardError {
            #expect(error.code == "JG_MEMORY_BUDGET_EXHAUSTED")
            #expect(!error.remediation.isEmpty)
            if case let .memoryBudgetExhausted(level, available, _) = error {
                #expect(level == .emergency)
                #expect(available == 200 * mib)
            } else {
                Issue.record("Unexpected error case: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Rejects model load with insufficientHeadroomForModel when active locked models fill budget")
    func rejectsLoadWhenLockedModelsConsumeBudget() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 3 * gib,
            maxConcurrentInferencesNominal: 2,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 8 * gib,
                availableHeadroomBytes: 5 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let lockedModel = FakeManagedModel(modelID: "locked-2gb", estimatedMemoryBytes: 2 * gib)
        let newcomer = FakeManagedModel(modelID: "newcomer-2gb", estimatedMemoryBytes: 2 * gib)

        try await watchdog.withModelLease(lockedModel) {
            do {
                _ = try await watchdog.withModelLease(newcomer) { "should-fail" }
                Issue.record("Expected insufficientHeadroomForModel")
            } catch let error as JetsamGuardError {
                #expect(error.code == "JG_INSUFFICIENT_HEADROOM_FOR_MODEL")
                if case let .insufficientHeadroomForModel(modelID, estimated, _, budgetLimit, locked) = error {
                    #expect(modelID == "newcomer-2gb")
                    #expect(estimated == 2 * gib)
                    #expect(budgetLimit == 3 * gib)
                    #expect(locked == 2 * gib)
                } else {
                    Issue.record("Unexpected error case: \(error)")
                }
            }
        }
    }

    @Test("Critical and elevated pressure clear MLX cache AFTER model unload so freed buffers do not stay stranded")
    func pressureEvictionClearsCacheAfterUnload() async throws {
        /// Simulates real mlx-swift allocator behavior: freeing a ModelContainer moves MLXArray
        /// buffers from activeMemory into cacheMemory until Memory.clearCache() runs.
        actor MLXLikeManagedModel: ManagedModelHandle {
            nonisolated let modelID: String
            nonisolated let estimatedMemoryBytes: UInt64
            private let memory: SimulatedMemoryController
            private let freedToCacheBytes: UInt64
            private(set) var unloadCount: Int = 0

            init(modelID: String, estimatedMemoryBytes: UInt64, freedToCacheBytes: UInt64, memory: SimulatedMemoryController) {
                self.modelID = modelID
                self.estimatedMemoryBytes = estimatedMemoryBytes
                self.freedToCacheBytes = freedToCacheBytes
                self.memory = memory
            }

            var isInUse: Bool { false }

            func unload() async {
                unloadCount += 1
                let existing = await memory.currentCacheMemoryBytes()
                await memory.setSimulatedCacheMemory(existing + freedToCacheBytes)
            }
        }

        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 6 * gib)
        let memory = SimulatedMemoryController(
            cacheMemoryBytes: 16 * mib,
            initialCacheLimitBytes: policy.baselineCacheLimitBytes
        )
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                processMemoryLimitBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        // 1. Verify .critical (memory warning) clears the 144 MiB deposited by unload().
        let gemma = MLXLikeManagedModel(
            modelID: "mlx-community/gemma-3-1b-it-qat-4bit",
            estimatedMemoryBytes: 900 * mib,
            freedToCacheBytes: 144 * mib,
            memory: memory
        )
        _ = try await watchdog.withModelLease(gemma) { "done" }
        await watchdog.handleMemoryWarning()

        #expect(await gemma.unloadCount == 1)
        #expect(await memory.currentCacheMemoryBytes() == 0)

        // 2. Recover to .nominal (first nominal sample starts hysteresis cooldown, second completes recovery),
        // load another model, and verify .elevated LRU eviction also clears cache after unload().
        let t0 = Date()
        await watchdog.evaluateSnapshot(
            SystemTelemetrySnapshot(
                timestamp: t0,
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                processMemoryLimitBytes: 3 * gib
            )
        )
        await watchdog.evaluateSnapshot(
            SystemTelemetrySnapshot(
                timestamp: t0.addingTimeInterval(policy.recoveryCooldownSeconds + 1),
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                processMemoryLimitBytes: 3 * gib
            )
        )
        #expect(await watchdog.currentPressureLevel == .nominal)

        let qwen = MLXLikeManagedModel(
            modelID: "mlx-community/Qwen2.5-0.5B-Instruct-4bit",
            estimatedMemoryBytes: 550 * mib,
            freedToCacheBytes: 65 * mib,
            memory: memory
        )
        _ = try await watchdog.withModelLease(qwen) { "done" }

        await watchdog.evaluateSnapshot(
            SystemTelemetrySnapshot(
                timestamp: t0.addingTimeInterval(policy.recoveryCooldownSeconds + 2),
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 800 * mib, // ~26% of 3 GiB -> .elevated
                processMemoryLimitBytes: 3 * gib
            )
        )

        #expect(await watchdog.currentPressureLevel == .elevated)
        #expect(await qwen.unloadCount == 1)
        #expect(await memory.currentCacheMemoryBytes() == 0)
    }
}
