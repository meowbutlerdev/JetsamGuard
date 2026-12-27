import Foundation
import Testing
@testable import JetsamGuardCore
@testable import JetsamGuardAdapters

@Suite("Concurrency Stress & Adapter Verification Tests")
struct ConcurrencyStressTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    @Test("50 concurrent tasks acquiring/releasing leases under pressure spikes have zero deadlocks, zero negative lease counts, and preserve residency budget")
    func fiftyConcurrentTasksUnderPressureSpikes() async {
        let policy = JetsamGuardPolicy(
            platform: .macOS,
            baselineCacheLimitBytes: 1 * gib,
            maxResidentModelBytes: 4 * gib,
            recoveryCooldownSeconds: 0.05,
            maxConcurrentInferencesNominal: 6,
            maxConcurrentInferencesThermalSerious: 2,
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

        let models = (0..<8).map { idx in
            FakeManagedModel(
                modelID: "stress-model-\(idx)",
                estimatedMemoryBytes: 1 * gib,
                unloadDelayNanoseconds: 200_000 // 0.2ms async unload to exercise actor reentrancy
            )
        }

        await withTaskGroup(of: Void.self) { group in
            // 50 concurrent worker tasks acquiring and releasing leases across the 8 models.
            for taskIdx in 0..<50 {
                let model = models[taskIdx % models.count]
                group.addTask {
                    do {
                        _ = try await watchdog.withModelLease(model) {
                            let resident = await watchdog.totalResidentModelBytes
                            #expect(resident <= policy.maxResidentModelBytes)
                            try? await Task.sleep(nanoseconds: 500_000)
                            return taskIdx
                        }
                    } catch is JetsamGuardError {
                        // Expected under pressure/concurrency/budget contention.
                    } catch {
                        Issue.record("Unexpected non-JetsamGuard error: \(error)")
                    }
                }
            }

            // Concurrent pressure & thermal spike injector.
            group.addTask {
                let base = Date()
                let headrooms: [UInt64] = [
                    10 * 1024 * 1024 * 1024, // nominal
                    4 * 1024 * 1024 * 1024,  // elevated
                    2 * 1024 * 1024 * 1024,  // critical
                    150 * 1024 * 1024,       // emergency
                    10 * 1024 * 1024 * 1024, // recovery
                ]
                for (step, headroom) in headrooms.enumerated() {
                    let snapshot = SystemTelemetrySnapshot(
                        timestamp: base.addingTimeInterval(Double(step) * 0.1),
                        physicalMemoryBytes: 16 * 1024 * 1024 * 1024,
                        availableHeadroomBytes: headroom,
                        thermalLevel: step == 2 ? .serious : .nominal
                    )
                    await watchdog.evaluateSnapshot(snapshot)
                    try? await Task.sleep(nanoseconds: 300_000)
                }
            }
        }

        // Post-stress invariants: zero leaked leases, zero active inferences, budget intact.
        #expect(await watchdog.activeInferenceCount == 0)
        #expect(await watchdog.totalResidentModelBytes <= policy.maxResidentModelBytes)
        for model in models {
            #expect(await watchdog.activeLeaseCount(for: model.modelID) == 0)
        }
    }

    @Test("AppleSystemTelemetryProvider reads live macOS physical memory and footprint cleanly")
    func appleSystemTelemetryProviderLiveSmokeTest() async {
        let provider = AppleSystemTelemetryProvider()
        let snapshot = await provider.currentSnapshot()

        #expect(snapshot.physicalMemoryBytes > 0)
        #expect(snapshot.availableHeadroomBytes <= snapshot.physicalMemoryBytes)
        #expect(snapshot.headroomRatio >= 0.0 && snapshot.headroomRatio <= 1.0)
    }

    @Test("ClosureMLXMemoryController delegates cache limit and clearCache operations cleanly")
    func closureMLXMemoryControllerBridge() async {
        let backing = SimulatedMemoryController(initialCacheLimitBytes: 512 * mib)
        let bridge = ClosureMLXMemoryController(
            activeMemory: { await backing.currentActiveMemoryBytes() },
            cacheMemory: { await backing.currentCacheMemoryBytes() },
            getCacheLimit: { await backing.currentCacheLimitBytes() },
            setCacheLimit: { await backing.setCacheLimitBytes($0) },
            clearCache: { await backing.clearCache() }
        )

        await bridge.setCacheLimitBytes(128 * mib)
        await bridge.clearCache()

        #expect(await bridge.currentCacheLimitBytes() == 128 * mib)
        #expect(await backing.clearCacheCallCount == 1)
    }
}
