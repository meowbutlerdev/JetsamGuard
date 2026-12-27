import Foundation
import Observation
import JetsamGuardCore
import JetsamGuardAdapters

#if canImport(UIKit)
import UIKit
#endif

public struct AutoTestStepResult: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let passed: Bool
    public let summary: String
}

@MainActor
@Observable
public final class DemoViewModel {
    // Live telemetry metrics
    public var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    public var availableHeadroomBytes: UInt64 = 0
    public var footprintBytes: UInt64 = 0
    public var pressureLevel: PressureLevel = .nominal
    public var thermalLevel: ThermalLevel = .nominal
    public var kvRecommendation: KVCacheRecommendation = .unbounded
    public var cacheLimitBytes: UInt64 = 0
    public var cacheMemoryBytes: UInt64 = 0
    public var residentModelIDs: [String] = []
    public var residentModelBytes: UInt64 = 0
    public var activeInferenceCount: Int = 0
    public var unguardedModelCount: Int = 0

    // Automated suite results
    public var autoTestResults: [AutoTestStepResult] = []
    public var autoTestProgress: String = ""
    public var isRunningAutoSuite: Bool = false

    // Manual controls
    public var isGuardEnabled: Bool = true
    public var modelChunkMiB: Int = 512
    public var isBusy: Bool = false
    public var lastStatusMessage: String = "Ready on device."
    public var eventLogs: [String] = []

    private let telemetry = AppleSystemTelemetryProvider()
    private let policy: JetsamGuardPolicy
    private let cacheController: DemoMetalCacheController
    private let watchdog: ResourceWatchdog

    private let osLogSink = OSLogEventSink(subsystem: "com.jetsamguard.demoapp", category: "Survivability")
    private var modelCounter: Int = 0
    private var unguardedModels: [RealMemoryModel] = []
    private var eventStreamTask: Task<Void, Never>?
    private var osLogTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    public init() {
        let recommended = JetsamGuardPolicy.recommendedForCurrentDevice()
        self.policy = recommended

        let cacheCtrl = DemoMetalCacheController(
            initialCacheLimitBytes: recommended.baselineCacheLimitBytes,
            activeBytesProvider: { AppleSystemTelemetryProvider.readProcessPhysicalFootprintBytes() }
        )
        self.cacheController = cacheCtrl
        self.watchdog = ResourceWatchdog(
            policy: recommended,
            memoryController: cacheCtrl,
            telemetry: telemetry
        )
    }

    public func start() {
        guard eventStreamTask == nil else { return }

        osLogTask = osLogSink.attach(to: watchdog)
        eventStreamTask = Task { [weak self] in
            guard let self else { return }
            await self.watchdog.startMonitoring()
            self.appendLog("Started monitoring (maxResident=\(Self.formatBytes(self.policy.maxResidentModelBytes)), baselineCache=\(Self.formatBytes(self.policy.baselineCacheLimitBytes)))")

            let stream = self.watchdog.events
            for await event in stream {
                if Task.isCancelled { break }
                self.appendLog(Self.formatEvent(event))
                await self.refreshMetrics()
            }
        }

        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshMetrics()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    public func refreshMetrics() async {
        let snap = await telemetry.currentSnapshot()
        physicalMemoryBytes = snap.physicalMemoryBytes
        availableHeadroomBytes = snap.availableHeadroomBytes
        footprintBytes = snap.memoryFootprintBytes
        pressureLevel = await watchdog.currentPressureLevel
        thermalLevel = await watchdog.currentThermalLevel
        kvRecommendation = await watchdog.currentKVCacheRecommendation
        cacheLimitBytes = await cacheController.currentCacheLimitBytes()
        cacheMemoryBytes = await cacheController.currentCacheMemoryBytes()
        residentModelIDs = await watchdog.residentModelIDs
        residentModelBytes = await watchdog.totalResidentModelBytes
        activeInferenceCount = await watchdog.activeInferenceCount
        unguardedModelCount = unguardedModels.count
    }

    /// One-tap automated on-device verification suite for iPhone 14 Pro.
    public func runAutomatedSuite() {
        guard !isRunningAutoSuite else { return }
        isRunningAutoSuite = true
        autoTestResults = []
        autoTestProgress = "Starting automated verification..."

        Task {
            defer {
                isRunningAutoSuite = false
                autoTestProgress = "Done! Tap 'Copy Report' to share results."
            }

            // Reset clean slate first
            await cleanupInternal()
            try? await Task.sleep(nanoseconds: 300_000_000)
            await refreshMetrics()

            // 1. Baseline Telemetry Check
            autoTestProgress = "1/4 Checking baseline iOS telemetry..."
            let baseSnap = await telemetry.currentSnapshot()
            let basePressure = await watchdog.currentPressureLevel
            let baseOK = baseSnap.physicalMemoryBytes > 0 && baseSnap.availableHeadroomBytes > 0
            autoTestResults.append(
                AutoTestStepResult(
                    name: "1. Baseline Telemetry",
                    passed: baseOK,
                    summary: "RAM=\(Self.formatBytes(baseSnap.physicalMemoryBytes)), headroom=\(Self.formatBytes(baseSnap.availableHeadroomBytes)) (\(Int(baseSnap.headroomRatio * 100))%), footprint=\(Self.formatBytes(baseSnap.memoryFootprintBytes)), pressure=\(basePressure.description)"
                )
            )
            appendLog("[AUTO 1/4] Baseline headroom=\(Self.formatBytes(baseSnap.availableHeadroomBytes)), pressure=\(basePressure)")

            // 2. Sequential 6x 512 MiB Real-Memory Model Load (#498)
            autoTestProgress = "2/4 Running 6x 512 MiB sequential load..."
            var seqModels: [RealMemoryModel] = []
            var peakFootprint: UInt64 = 0
            var peakResident: UInt64 = 0
            var completedLoads = 0
            var safeBlockCode: String?

            for idx in 1...6 {
                let model = RealMemoryModel(modelID: "auto-seq-\(idx)", sizeMiB: 512, usesMetalBuffer: true)
                seqModels.append(model)
                do {
                    try await watchdog.withModelLease(model) {
                        await model.allocateIfNeeded()
                        await self.cacheController.retainSimulatedCache(megabytes: 64)
                        let fp = AppleSystemTelemetryProvider.readProcessPhysicalFootprintBytes()
                        let res = await self.watchdog.totalResidentModelBytes
                        if fp > peakFootprint { peakFootprint = fp }
                        if res > peakResident { peakResident = res }
                        completedLoads += 1
                        await self.refreshMetrics()
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                } catch let err as JetsamGuardError {
                    safeBlockCode = err.code
                    appendLog("[AUTO 2/4] Safe guard block at #\(idx): \(err.code)")
                    break
                } catch {
                    appendLog("[AUTO 2/4] Error at #\(idx): \(error.localizedDescription)")
                    break
                }
            }

            var evictedCount = 0
            for m in seqModels {
                evictedCount += await m.unloadCount
            }
            let budgetOK = peakResident <= policy.maxResidentModelBytes && (evictedCount > 0 || safeBlockCode != nil)
            autoTestResults.append(
                AutoTestStepResult(
                    name: "2. 6x 512 MiB Sequential (#498)",
                    passed: budgetOK,
                    summary: "loaded=\(completedLoads)/6, evicted=\(evictedCount), peakFootprint=\(Self.formatBytes(peakFootprint)), peakResident=\(Self.formatBytes(peakResident)) / \(Self.formatBytes(policy.maxResidentModelBytes))" + (safeBlockCode.map { ", blocked=\($0)" } ?? "")
                )
            )
            appendLog("[AUTO 2/4] Done: loaded=\(completedLoads)/6, evicted=\(evictedCount), peakFP=\(Self.formatBytes(peakFootprint))")

            // 3. Active Lease Protection + Real UIApplication Memory Warning Notification
            autoTestProgress = "3/4 Testing active lease protection + memory warning..."
            let activeModel = RealMemoryModel(modelID: "auto-active-protected", sizeMiB: 256, usesMetalBuffer: true)
            var unloadedDuringInference = false
            var pendingFlaggedDuringInference = false
            var unloadedAfterRelease = false
            var step3BlockedReason: String?

            do {
                try await watchdog.withModelLease(activeModel) {
                    await activeModel.setInUse(true)
                    await activeModel.allocateIfNeeded()
                    await self.refreshMetrics()

                    // Fire real iOS memory warning notification mid-inference
                    #if canImport(UIKit)
                    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
                    #else
                    await self.watchdog.handleMemoryWarning()
                    #endif

                    // Wait briefly for notification delivery & watchdog defense
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    unloadedDuringInference = (await activeModel.unloadCount) > 0
                    pendingFlaggedDuringInference = await self.watchdog.isPendingEviction(modelID: activeModel.modelID)
                    await self.refreshMetrics()

                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await activeModel.setInUse(false)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
                unloadedAfterRelease = (await activeModel.unloadCount) == 1
            } catch let err as JetsamGuardError {
                step3BlockedReason = err.code
            } catch {
                step3BlockedReason = error.localizedDescription
            }

            let step3Passed: Bool
            let step3Summary: String
            if let reason = step3BlockedReason {
                // If device was already in emergency, safe admission rejection is also valid survivability.
                step3Passed = (reason == "JG_MEMORY_BUDGET_EXHAUSTED")
                step3Summary = "Admission safely blocked under live pressure: \(reason)"
            } else {
                step3Passed = !unloadedDuringInference && pendingFlaggedDuringInference && unloadedAfterRelease
                step3Summary = "protectedMidInference=\(!unloadedDuringInference), pendingEviction=\(pendingFlaggedDuringInference), evictedOnRelease=\(unloadedAfterRelease)"
            }
            autoTestResults.append(
                AutoTestStepResult(
                    name: "3. Active Lease + Memory Warning",
                    passed: step3Passed,
                    summary: step3Summary
                )
            )
            appendLog("[AUTO 3/4] \(step3Summary)")

            // 4. FallbackAdvisor Live Probe (4,000 tokens, .standard vs .strictOnDevice)
            autoTestProgress = "4/4 Probing FallbackAdvisor (4,000 tokens)..."
            let candidates: [InferenceRoute] = [
                .appleSystemModel(contextLimit: 4096),
                .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * 1024 * 1024 * 1024),
                .cloudAPI(providerID: "cloud-fallback"),
            ]
            var standardRoute = "error"
            do {
                let d = try await watchdog.recommendRoute(
                    for: InferenceRequestDescriptor(estimatedPromptTokens: 4_000, privacyClass: .standard),
                    candidates: candidates
                )
                standardRoute = d.selectedRoute.routeID
            } catch let err as JetsamGuardError {
                standardRoute = err.code
            } catch {}

            var strictResult = "error"
            var strictNoCloudLeak = false
            do {
                let d = try await watchdog.recommendRoute(
                    for: InferenceRequestDescriptor(estimatedPromptTokens: 4_000, privacyClass: .strictOnDevice),
                    candidates: candidates
                )
                strictResult = d.selectedRoute.routeID
                strictNoCloudLeak = !d.selectedRoute.routeID.hasPrefix("cloud_api:")
            } catch let err as JetsamGuardError {
                strictResult = err.code
                strictNoCloudLeak = (err.code == "JG_NO_ELIGIBLE_ROUTE")
            } catch {}

            let step4Passed = standardRoute != "apple_system_model" && strictNoCloudLeak
            autoTestResults.append(
                AutoTestStepResult(
                    name: "4. FallbackAdvisor (4,000 tok)",
                    passed: step4Passed,
                    summary: "standard -> \(standardRoute) | strictOnDevice -> \(strictResult) (noCloudLeak=\(strictNoCloudLeak))"
                )
            )
            appendLog("[AUTO 4/5] standard=\(standardRoute), strict=\(strictResult)")

            // 5. Hysteresis Recovery Check (5s cooldown after Step 3's memory warning)
            autoTestProgress = "5/5 Verifying 5s hysteresis recovery to nominal..."
            try? await Task.sleep(nanoseconds: 5_500_000_000)
            let postRecoverySnap = await telemetry.currentSnapshot()
            await watchdog.evaluateSnapshot(postRecoverySnap)
            let recoveredLevel = await watchdog.currentPressureLevel
            let recoveredCacheLimit = await cacheController.currentCacheLimitBytes()
            let step5Passed = (recoveredLevel == .nominal) && (recoveredCacheLimit == policy.baselineCacheLimitBytes)
            autoTestResults.append(
                AutoTestStepResult(
                    name: "5. Hysteresis Recovery (5s)",
                    passed: step5Passed,
                    summary: "pressure=\(recoveredLevel.description), cacheLimit=\(Self.formatBytes(recoveredCacheLimit)), headroom=\(Self.formatBytes(postRecoverySnap.availableHeadroomBytes)) (\(Int(postRecoverySnap.headroomRatio * 100))%)"
                )
            )
            appendLog("[AUTO 5/5] Recovered pressure=\(recoveredLevel), cacheLimit=\(Self.formatBytes(recoveredCacheLimit))")

            await refreshMetrics()
            let passedCount = autoTestResults.filter(\.passed).count
            lastStatusMessage = "Auto Suite Complete: \(passedCount)/\(autoTestResults.count) passed."
        }
    }

    /// Loads one real-memory model chunk and holds an active lease for `holdSeconds`.
    public func loadAndRunModel(holdSeconds: Double = 3.0) {
        Task {
            modelCounter += 1
            let modelID = "real-mlx-model-\(modelCounter)"
            let model = RealMemoryModel(modelID: modelID, sizeMiB: modelChunkMiB, usesMetalBuffer: true)

            if !isGuardEnabled {
                await model.allocateIfNeeded()
                await cacheController.retainSimulatedCache(megabytes: 64)
                unguardedModels.append(model)
                lastStatusMessage = "[GUARD OFF] Allocated \(modelID) (\(modelChunkMiB) MiB) without eviction."
                appendLog(lastStatusMessage)
                await refreshMetrics()
                return
            }

            do {
                lastStatusMessage = "Acquiring lease for \(modelID) (\(modelChunkMiB) MiB)..."
                try await watchdog.withModelLease(model) {
                    await model.setInUse(true)
                    await model.allocateIfNeeded()
                    await self.cacheController.retainSimulatedCache(megabytes: 64)
                    self.lastStatusMessage = "Running inference on \(modelID) for \(Int(holdSeconds))s..."
                    self.appendLog("Lease active: \(modelID) (\(self.modelChunkMiB) MiB committed)")
                    await self.refreshMetrics()
                    try? await Task.sleep(nanoseconds: UInt64(holdSeconds * 1_000_000_000))
                    await model.setInUse(false)
                }
                lastStatusMessage = "Completed inference on \(modelID)."
                appendLog("Lease released: \(modelID)")
            } catch let error as JetsamGuardError {
                lastStatusMessage = "[\(error.code)] \(error.remediation)"
                appendLog("BLOCKED [\(error.code)]: \(error.remediation)")
            } catch {
                lastStatusMessage = "Error: \(error.localizedDescription)"
                appendLog(lastStatusMessage)
            }

            await refreshMetrics()
        }
    }

    /// Clears any manually allocated unguarded buffers and forces an idle sweep.
    public func clearAll() {
        Task {
            await cleanupInternal()
            lastStatusMessage = "Cleared buffers & cache."
            appendLog(lastStatusMessage)
            await refreshMetrics()
        }
    }

    private func cleanupInternal() async {
        for model in unguardedModels {
            await model.unload()
        }
        unguardedModels.removeAll()
        await cacheController.clearCache()
        await watchdog.handleEnterBackground()
        await watchdog.handleEnterForeground()
    }

    public func buildClipboardReport() -> String {
        let suiteLines = autoTestResults.map { res in
            "[\(res.passed ? "PASS" : "FAIL")] \(res.name): \(res.summary)"
        }.joined(separator: "\n")

        let header = """
        === JetsamGuard iPhone 14 Pro Auto Report ===
        Physical RAM: \(Self.formatBytes(physicalMemoryBytes))
        phys_footprint: \(Self.formatBytes(footprintBytes))
        os_proc_available_memory: \(Self.formatBytes(availableHeadroomBytes))
        Pressure: \(pressureLevel.description) | Thermal: \(thermalLevel.description)
        KV Recommendation: \(kvRecommendation.description)
        Policy maxResident: \(Self.formatBytes(policy.maxResidentModelBytes))
        Cache Limit: \(Self.formatBytes(cacheLimitBytes)) | Cache Used: \(Self.formatBytes(cacheMemoryBytes))
        --- Auto Suite Results ---
        \(suiteLines.isEmpty ? "(not run)" : suiteLines)
        --- Recent Events ---
        """
        return header + "\n" + eventLogs.prefix(35).joined(separator: "\n")
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        eventLogs.insert(line, at: 0)
        if eventLogs.count > 120 {
            eventLogs.removeLast(eventLogs.count - 120)
        }
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gib >= 1.0 {
            return String(format: "%.2f GiB", gib)
        }
        let mib = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MiB", mib)
    }

    private static func formatEvent(_ event: JetsamGuardEvent) -> String {
        switch event.kind {
        case let .pressureChanged(from, to, available, ratio):
            return "PRESSURE \(from) -> \(to) (headroom \(formatBytes(available)), \(Int(ratio * 100))%)"
        case let .cacheLimitAdjusted(_, newBytes, reason):
            return "CACHE LIMIT -> \(formatBytes(newBytes)) (\(reason))"
        case let .cacheCleared(reason, prev):
            return "CLEAR CACHE (\(reason), freed \(formatBytes(prev)))"
        case let .modelRegistered(id, bytes, total):
            return "REGISTERED \(id) (\(formatBytes(bytes)), total \(formatBytes(total)))"
        case let .modelFootprintReconciled(id, previous, measured, total):
            return "RECONCILED \(id) (\(formatBytes(previous)) -> \(formatBytes(measured)), total \(formatBytes(total)))"
        case let .modelEvicted(id, freed, reason):
            return "EVICTED \(id) (freed \(formatBytes(freed)), \(reason))"
        case let .modelEvictionDeferred(id, leases, reason):
            return "DEFERRED EVICTION \(id) (activeLeases=\(leases), \(reason))"
        case let .leaseStopRequested(id, _, reason):
            return "EARLY STOP \(id) (\(reason.rawValue))"
        case let .admissionRejected(id, code, _):
            return "REJECTED \(id) [\(code)]"
        case let .thermalThrottlingEngaged(level, slots, kv):
            return "THERMAL \(level) (maxSlots=\(slots), kv=\(kv))"
        case let .thermalRecovered(level):
            return "THERMAL RECOVERED -> \(level)"
        case let .backgroundCleanupExecuted(ids, cleared):
            return "BACKGROUND CLEANUP (evicted=\(ids.count), cacheCleared=\(cleared))"
        case let .idleModelUnloaded(id, secs):
            return "IDLE UNLOAD \(id) (after \(Int(secs))s)"
        case let .routeRecommended(routeID, rejectedCount, kv):
            return "ROUTE -> \(routeID) (skipped=\(rejectedCount), kv=\(kv))"
        case let .fallbackTriggered(reason, target):
            return "FALLBACK (\(reason) -> \(target ?? "none"))"
        }
    }
}
