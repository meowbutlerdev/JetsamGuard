import Foundation
import Testing
@testable import JetsamGuardCore
@testable import JetsamGuardAdapters

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _reason: LeaseStopReason?

    func set(_ reason: LeaseStopReason) {
        lock.withLock { _reason = reason }
    }

    var reason: LeaseStopReason? {
        lock.withLock { _reason }
    }
}

private enum TestLoadFailure: Error {
    case weightsDownloadFailed
}

@Suite("v1.0 Release Readiness Tests (Calibration, Cooperative Stop, OSLog, FoundationModels)")
struct ReleaseReadinessTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    // MARK: - 1. Measured Residency Reconciliation

    @Test("Auto-reconciles overestimated model footprint from activeMemory delta so a second model fits without eviction")
    func measuredFootprintAutoReconciliationImprovesBudgetAccuracy() async throws {
        // Budget = 1,400 MiB. Two models each estimate 900 MiB (1,800 MiB > 1,400 MiB),
        // but real activeMemory delta is 660 MiB each (1,320 MiB <= 1,400 MiB).
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 1_400 * mib,
            idleUnloadIntervalSeconds: 0,
            pollingIntervalSeconds: 0,
            reconcileMeasuredFootprint: true
        )
        let memory = SimulatedMemoryController(activeMemoryBytes: 100 * mib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                processMemoryLimitBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let llama = FakeManagedModel(modelID: "llama-1b-4bit", estimatedMemoryBytes: 900 * mib)
        let gemma = FakeManagedModel(modelID: "gemma-1b-4bit", estimatedMemoryBytes: 900 * mib)

        // Load llama: activeMemory rises by 660 MiB (100 -> 760 MiB).
        _ = try await watchdog.withModelLease(llama) {
            await memory.setSimulatedActiveMemory(760 * mib)
            return "llama-ok"
        }

        // Registry must have reconciled llama from 900 MiB down to 660 MiB.
        #expect(await watchdog.residentFootprintBytes(for: "llama-1b-4bit") == 660 * mib)
        #expect(await watchdog.totalResidentModelBytes == 660 * mib)

        // Now load gemma (estimated 900 MiB). Since 660 + 900 = 1,560 > 1,400, llama would be evicted
        // unless we use a 1,600 MiB budget; verify with a 700 MiB second model that fits because of reconciliation!
        let qwen = FakeManagedModel(modelID: "qwen-0.5b-4bit", estimatedMemoryBytes: 700 * mib)
        _ = try await watchdog.withModelLease(qwen) {
            await memory.setSimulatedActiveMemory((760 + 480) * mib)
            return "qwen-ok"
        }

        // Without reconciliation (900 + 700 = 1,600 > 1,400), llama would have been evicted!
        // With reconciliation (660 + 700 = 1,360 <= 1,400), BOTH remain resident.
        #expect(await llama.unloadCount == 0)
        #expect(await watchdog.residentModelIDs == ["llama-1b-4bit", "qwen-0.5b-4bit"])
        #expect(await watchdog.residentFootprintBytes(for: "qwen-0.5b-4bit") == 480 * mib)
        #expect(await watchdog.totalResidentModelBytes == (660 + 480) * mib)
        _ = gemma
    }

    @Test("Explicit updateMeasuredFootprint trims idle LRU models if actual footprint exceeds budget")
    func measuredFootprintGrowthTrimsIdleLRUModels() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 1_500 * mib,
            idleUnloadIntervalSeconds: 0,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let oldModel = FakeManagedModel(modelID: "old-idle", estimatedMemoryBytes: 600 * mib)
        let newModel = FakeManagedModel(modelID: "new-model", estimatedMemoryBytes: 700 * mib)

        _ = try await watchdog.withModelLease(oldModel) { "ok" }
        _ = try await watchdog.withModelLease(newModel) { "ok" }
        #expect(await watchdog.residentModelIDs == ["old-idle", "new-model"])

        // Actual footprint of new-model turns out to be 1,100 MiB (600 + 1,100 = 1,700 > 1,500).
        await watchdog.updateMeasuredFootprint(for: "new-model", bytes: 1_100 * mib)

        #expect(await oldModel.unloadCount == 1)
        #expect(await watchdog.residentModelIDs == ["new-model"])
        #expect(await watchdog.totalResidentModelBytes == 1_100 * mib)
        #expect(await memory.clearCacheCallCount >= 1)
    }

    @Test("Failed initial load drops phantom registration and manual eviction protects active leases")
    func phantomRegistrationDroppedAndManualEvictionWorks() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 2 * gib,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let brokenModel = FakeManagedModel(modelID: "broken-download", estimatedMemoryBytes: 1 * gib)
        do {
            let _: String = try await watchdog.withModelLease(brokenModel) {
                throw TestLoadFailure.weightsDownloadFailed
            }
            Issue.record("Expected TestLoadFailure to be thrown")
        } catch TestLoadFailure.weightsDownloadFailed {
            // Expected
        }

        // Phantom registration must NOT remain in residency budget.
        #expect(await watchdog.totalResidentModelBytes == 0)
        #expect(await watchdog.residentModelIDs.isEmpty)

        // Manual eviction evicts idle models but never unloads active leases.
        let idle = FakeManagedModel(modelID: "idle-model", estimatedMemoryBytes: 500 * mib)
        let active = FakeManagedModel(modelID: "active-model", estimatedMemoryBytes: 500 * mib)
        _ = try await watchdog.withModelLease(idle) { "ok" }

        _ = try await watchdog.withModelLease(active) {
            let evictedActive = await watchdog.evictModel(modelID: "active-model")
            #expect(evictedActive == false)
            #expect(await active.unloadCount == 0)

            let evictedIdle = await watchdog.evictAllIdleModels()
            #expect(evictedIdle == ["idle-model"])
            #expect(await idle.unloadCount == 1)
            return "done"
        }

        let evictedAfter = await watchdog.evictModel(modelID: "active-model")
        #expect(evictedAfter == true)
        #expect(await active.unloadCount == 1)
        #expect(await watchdog.totalResidentModelBytes == 0)
    }

    // MARK: - 2. Cooperative Early-Stop LeaseContext

    @Test("Emergency pressure triggers cooperative early-stop via LeaseContext, preserves partial output, and evicts immediately on exit")
    func emergencyPressureTriggersCooperativeEarlyStop() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 2 * gib,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(cacheMemoryBytes: 128 * mib)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                processMemoryLimitBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let model = FakeManagedModel(modelID: "gemma-3-1b", estimatedMemoryBytes: 900 * mib)
        let callbackFlag = LockedFlag()

        let partialOutput = try await watchdog.withModelLease(model) { context in
            context.onStop { reason in
                callbackFlag.set(reason)
            }
            #expect(!context.shouldStopGenerating)

            var generatedTokens: [String] = []
            for step in 0..<20 {
                if step == 5 {
                    // Simulate sudden .emergency memory pressure mid-generation.
                    await watchdog.evaluateSnapshot(
                        SystemTelemetrySnapshot(
                            physicalMemoryBytes: 6 * gib,
                            availableHeadroomBytes: 120 * mib,
                            processMemoryLimitBytes: 3 * gib
                        )
                    )
                }

                if context.shouldStopGenerating {
                    #expect(context.stopReason == .memoryEmergency)
                    // Still protected while inside lease!
                    #expect(await model.unloadCount == 0)
                    break
                }
                generatedTokens.append("tok\(step)")
            }
            return generatedTokens.joined(separator: " ")
        }

        // Partial output preserved cleanly (stopped right at step 5).
        #expect(partialOutput == "tok0 tok1 tok2 tok3 tok4")
        #expect(callbackFlag.reason == .memoryEmergency)

        // Immediately upon lease exit, deferred eviction unloads model & clears cache.
        #expect(await model.unloadCount == 1)
        #expect(await watchdog.totalResidentModelBytes == 0)
        #expect(await memory.currentCacheMemoryBytes() == 0)
    }

    @Test("Thermal .critical triggers LeaseContext early-stop when rejectLocalMLXOnThermalCritical is enabled")
    func thermalCriticalTriggersCooperativeEarlyStop() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 2 * gib,
            rejectLocalMLXOnThermalCritical: true,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let model = FakeManagedModel(modelID: "llama-1b", estimatedMemoryBytes: 800 * mib)
        let reasonSeen: LeaseStopReason? = try await watchdog.withModelLease(model) { context in
            await watchdog.handleThermalStateChange(.critical)
            #expect(context.shouldStopGenerating)
            return context.stopReason
        }
        #expect(reasonSeen == .thermalCritical)
    }

    // MARK: - 3. OSLogEventSink

    @Test("OSLogEventSink formats new and existing events cleanly and attaches/detaches without leaking")
    func osLogEventSinkFormatsAndAttaches() async throws {
        let sink = OSLogEventSink(subsystem: "com.jetsamguard.tests", category: "UnitTest")

        let reconciledEvent = JetsamGuardEvent(
            kind: .modelFootprintReconciled(
                modelID: "llama-1b",
                previousBytes: 900 * mib,
                measuredBytes: 660 * mib,
                totalResidentBytes: 660 * mib
            )
        )
        let stopEvent = JetsamGuardEvent(
            kind: .leaseStopRequested(
                modelID: "llama-1b",
                leaseID: UUID(),
                reason: .memoryEmergency
            )
        )

        let reconciledMsg = OSLogEventSink.formatMessage(for: reconciledEvent)
        let stopMsg = OSLogEventSink.formatMessage(for: stopEvent)
        #expect(reconciledMsg.contains("footprintReconciled"))
        #expect(reconciledMsg.contains("llama-1b"))
        #expect(stopMsg.contains("leaseStopRequested"))
        #expect(stopMsg.contains("memory_emergency"))

        let watchdog = ResourceWatchdog(
            policy: .recommendedForCurrentDevice(),
            memoryController: NoOpMemoryController(),
            telemetry: SimulatedTelemetryProvider(
                initialSnapshot: SystemTelemetrySnapshot(
                    physicalMemoryBytes: 8 * gib,
                    availableHeadroomBytes: 4 * gib
                )
            )
        )
        let task = sink.attach(to: watchdog)
        await watchdog.handleMemoryWarning()
        task.cancel()
        await task.value
    }

    // MARK: - 4. FoundationModelsBridge & Jetsam Ceiling Preservation

    @Test("FoundationModelsBridge feeds unavailability into FallbackAdvisor and builds lossless handoff snapshots")
    func foundationModelsBridgeRoutesAndBuildsHandoffSnapshot() throws {
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 6 * gib)
        let advisor = FallbackAdvisor(policy: policy)

        let unavailableRoute = FoundationModelsBridge.candidateRoute(
            availabilityOverride: .unavailable(reason: "apple_intelligence_not_enabled")
        )
        let localMLX = InferenceRoute.localMLX(
            modelID: "gemma-3-1b-qat",
            estimatedMemoryBytes: 700 * mib
        )

        let decision = try advisor.recommendRoute(
            for: InferenceRequestDescriptor(estimatedPromptTokens: 512),
            candidates: [unavailableRoute, localMLX],
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 2 * gib
        )

        #expect(decision.selectedRoute == localMLX)
        #expect(decision.rejections.count == 1)
        #expect(decision.rejections.first?.reason == .systemModelUnavailable)

        // Verify handoff snapshot round-trip.
        let snapshot = FoundationModelsBridge.makeHandoffSnapshot(
            conversationID: "conv-42",
            messages: [
                PortableTranscriptMessage(role: .system, content: "Be concise."),
                PortableTranscriptMessage(role: .user, content: "Summarize this document."),
            ],
            estimatedTokenCount: 3_600
        )
        let data = try snapshot.encodedJSON()
        let decoded = try PortableTranscriptSnapshot.decodedJSON(from: data)
        #expect(decoded.sourceRouteID == "apple_system_model")
        #expect(decoded.escalationReason == .contextWindowExceeded)
        #expect(decoded.messages.count == 2)
    }

    @Test("OS memoryPressure stream event preserves iOS processMemoryLimitBytes Jetsam ceiling")
    func memoryPressureStreamPreservesProcessMemoryLimit() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let initial = SystemTelemetrySnapshot(
            physicalMemoryBytes: 6 * gib,
            availableHeadroomBytes: 2 * gib,
            memoryFootprintBytes: 1 * gib,
            processMemoryLimitBytes: 3 * gib
        )
        let telemetry = SimulatedTelemetryProvider(initialSnapshot: initial)
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)

        await watchdog.startMonitoring()
        // Allow monitoring task to register stream continuation before emitting.
        try await Task.sleep(nanoseconds: 20_000_000)
        await telemetry.emitMemoryPressure(.warning, at: Date())
        try await Task.sleep(nanoseconds: 50_000_000)

        let last = await watchdog.lastSnapshot
        #expect(last?.processMemoryLimitBytes == 3 * gib)
        #expect(await watchdog.currentPressureLevel == .elevated)
        await watchdog.stopMonitoring()
    }

    @Test("RouteRejectionReason and LeaseStopReason act as extensible Open Enums with single-value JSON encoding")
    func openEnumTypesRoundTripAsSingleValueJSON() throws {
        let customRejection = RouteRejectionReason(rawValue: "low_power_mode_active")
        let encodedRejection = try JSONEncoder().encode(customRejection)
        #expect(String(data: encodedRejection, encoding: .utf8) == "\"low_power_mode_active\"")
        let decodedRejection = try JSONDecoder().decode(RouteRejectionReason.self, from: encodedRejection)
        #expect(decodedRejection == customRejection)

        let customStop = LeaseStopReason(rawValue: "user_background_budget_exceeded")
        let encodedStop = try JSONEncoder().encode(customStop)
        #expect(String(data: encodedStop, encoding: .utf8) == "\"user_background_budget_exceeded\"")
        let decodedStop = try JSONDecoder().decode(LeaseStopReason.self, from: encodedStop)
        #expect(decodedStop == customStop)
    }

    @Test("Duplicate releaseLease(token) is strictly idempotent and never steals another active lease")
    func duplicateReleaseLeaseIsIdempotent() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 2 * gib,
            maxConcurrentInferencesNominal: 2,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let model = FakeManagedModel(modelID: "shared-model", estimatedMemoryBytes: 800 * mib)
        let tokenA = try await watchdog.acquireLease(for: model)
        let tokenB = try await watchdog.acquireLease(for: model)
        #expect(await watchdog.activeInferenceCount == 2)
        #expect(await watchdog.activeLeaseCount(for: "shared-model") == 2)

        // Trigger memory warning so pendingEviction is set while both leases are active.
        await watchdog.handleMemoryWarning()
        #expect(await watchdog.isPendingEviction(modelID: "shared-model") == true)
        #expect(await model.unloadCount == 0)

        // Release tokenA TWICE; the duplicate release must be a complete no-op.
        await watchdog.releaseLease(tokenA)
        await watchdog.releaseLease(tokenA)

        // tokenB must still be fully protected and model must NOT be unloaded mid-inference.
        #expect(await watchdog.activeInferenceCount == 1)
        #expect(await watchdog.activeLeaseCount(for: "shared-model") == 1)
        #expect(await model.unloadCount == 0)

        // Releasing tokenB finally drops active leases to 0 and triggers deferred eviction.
        await watchdog.releaseLease(tokenB)
        #expect(await watchdog.activeInferenceCount == 0)
        #expect(await watchdog.activeLeaseCount(for: "shared-model") == 0)
        #expect(await model.unloadCount == 1)
    }

    @Test("withModelLease propagates injected synthetic timestamp consistently to releaseLease for sweepIdleModels")
    func withModelLeaseHonorsInjectedTimestampForIdleSweep() async throws {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 2 * gib,
            idleUnloadIntervalSeconds: 120.0,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController()
        let t0 = Date(timeIntervalSince1970: 10_000)
        let telemetry = SimulatedTelemetryProvider(
            initialSnapshot: SystemTelemetrySnapshot(
                timestamp: t0,
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib
            )
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        let model = FakeManagedModel(modelID: "synthetic-clock-model", estimatedMemoryBytes: 500 * mib)
        _ = try await watchdog.withModelLease(model, at: t0) { "done" }

        // Before 120s elapsed: still resident.
        let early = await watchdog.sweepIdleModels(at: t0.addingTimeInterval(60))
        #expect(early.isEmpty)
        #expect(await model.unloadCount == 0)

        // After 121s elapsed relative to synthetic t0: unloaded cleanly.
        let late = await watchdog.sweepIdleModels(at: t0.addingTimeInterval(121))
        #expect(late == ["synthetic-clock-model"])
        #expect(await model.unloadCount == 1)
    }
}
