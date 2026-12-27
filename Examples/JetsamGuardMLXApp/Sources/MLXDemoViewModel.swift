import Foundation
import Observation
import MLX
import MLXLMCommon
import JetsamGuardCore
import JetsamGuardAdapters

#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
public final class MLXDemoViewModel {
    // Live iOS + MLX telemetry
    public var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    public var availableHeadroomBytes: UInt64 = 0
    public var headroomPercent: Int = 100
    public var footprintBytes: UInt64 = 0
    public var mlxActiveBytes: UInt64 = 0
    public var mlxCacheBytes: UInt64 = 0
    public var mlxCacheLimitBytes: UInt64 = 0
    public var pressureLevel: PressureLevel = .nominal
    public var thermalLevel: ThermalLevel = .nominal
    public var kvRecommendation: KVCacheRecommendation = .unbounded
    public var residentModelIDs: [String] = []
    public var residentModelBytes: UInt64 = 0

    // Prompt & generation state
    public var selectedSpec: MLXModelSpec = .qwen05B
    public var promptText: String = "Explain iOS Jetsam in 2 short sentences."
    public var generatedOutput: String = ""
    public var downloadProgress: Double = 0
    public var isGenerating: Bool = false
    public var lastStatus: String = "Ready. Select a model and tap Generate."
    public var sequentialSwitchResults: [String] = []
    public var eventLogs: [String] = []

    private let telemetry = AppleSystemTelemetryProvider()
    private let policy: JetsamGuardPolicy
    private let mlxBridge: ClosureMLXMemoryController
    private let watchdog: ResourceWatchdog

    private let osLogSink = OSLogEventSink(subsystem: "com.jetsamguard.mlxapp", category: "Survivability")
    private var handles: [String: MLXManagedModel] = [:]
    private var eventTask: Task<Void, Never>?
    private var osLogTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    public init() {
        let recommended = JetsamGuardPolicy.recommendedForCurrentDevice()
        self.policy = recommended

        // Official 10-line JetsamGuard <-> MLX.Memory bridge
        let bridge = ClosureMLXMemoryController(
            activeMemory: { UInt64(max(0, MLX.Memory.activeMemory)) },
            cacheMemory: { UInt64(max(0, MLX.Memory.cacheMemory)) },
            getCacheLimit: { UInt64(max(0, MLX.Memory.cacheLimit)) },
            setCacheLimit: { MLX.Memory.cacheLimit = Int(min($0, UInt64(Int.max))) },
            clearCache: { MLX.Memory.clearCache() }
        )
        self.mlxBridge = bridge
        self.watchdog = ResourceWatchdog(
            policy: recommended,
            memoryController: bridge,
            telemetry: telemetry
        )
    }

    public func start() {
        guard eventTask == nil else { return }

        osLogTask = osLogSink.attach(to: watchdog)
        eventTask = Task { [weak self] in
            guard let self else { return }
            await self.watchdog.startMonitoring()
            self.appendLog("Watchdog started (maxResident=\(Self.formatBytes(self.policy.maxResidentModelBytes)), baselineCache=\(Self.formatBytes(self.policy.baselineCacheLimitBytes)))")

            for await event in self.watchdog.events {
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
        headroomPercent = Int(snap.headroomRatio * 100)
        footprintBytes = snap.memoryFootprintBytes
        mlxActiveBytes = await mlxBridge.currentActiveMemoryBytes()
        mlxCacheBytes = await mlxBridge.currentCacheMemoryBytes()
        mlxCacheLimitBytes = await mlxBridge.currentCacheLimitBytes()
        pressureLevel = await watchdog.currentPressureLevel
        thermalLevel = await watchdog.currentThermalLevel
        kvRecommendation = await watchdog.currentKVCacheRecommendation
        residentModelIDs = await watchdog.residentModelIDs
        residentModelBytes = await watchdog.totalResidentModelBytes
    }

    /// Runs real on-device MLX LLM inference protected by `ResourceWatchdog.withModelLease`.
    public func runRealInference() {
        guard !isGenerating else { return }
        isGenerating = true
        generatedOutput = ""
        downloadProgress = 0

        let spec = selectedSpec
        let prompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            defer {
                isGenerating = false
            }

            let handle = modelHandle(for: spec)
            do {
                lastStatus = "Checking JetsamGuard budget & acquiring lease for \(spec.displayName)..."
                appendLog("Requesting lease: \(spec.id)")

                var stoppedEarlyReason: LeaseStopReason?
                let responseText = try await watchdog.withModelLease(handle) { context in
                    await handle.setInUse(true)
                    do {
                        let kvPolicy = await self.watchdog.currentKVCacheRecommendation
                        let params = Self.makeGenerateParameters(for: kvPolicy)
                        self.appendLog("KV policy applied: \(kvPolicy.description)")

                        self.lastStatus = "Loading / downloading \(spec.displayName)..."
                        let container = try await handle.loadIfNeeded { fraction in
                            Task { @MainActor [weak self] in
                                self?.downloadProgress = fraction
                            }
                        }

                        self.downloadProgress = 1.0
                        self.lastStatus = "Generating tokens on Apple Silicon GPU..."
                        await self.refreshMetrics()

                        let session = ChatSession(container, generateParameters: params)
                        var fullText = ""
                        for try await chunk in session.streamResponse(to: prompt.isEmpty ? "Hello!" : prompt) {
                            if context.shouldStopGenerating {
                                stoppedEarlyReason = context.stopReason
                                self.appendLog("Cooperative early-stop triggered (\(context.stopReason?.rawValue ?? "unknown"))")
                                break
                            }
                            fullText += chunk
                            self.generatedOutput = fullText
                        }
                        await handle.setInUse(false)
                        return fullText
                    } catch {
                        await handle.setInUse(false)
                        throw error
                    }
                }

                if let stoppedEarlyReason {
                    lastStatus = "Stopped early (\(stoppedEarlyReason.rawValue)) preserving \(responseText.count) chars."
                } else {
                    lastStatus = "Done (\(responseText.count) chars). Watch MLX active/cache memory above."
                }
                appendLog("Inference completed (\(responseText.count) chars)")
            } catch let err as JetsamGuardError {
                lastStatus = "Blocked [\(err.code)]: \(err.remediation)"
                appendLog("BLOCKED [\(err.code)]: \(err.remediation)")
            } catch {
                lastStatus = "Error: \(error.localizedDescription)"
                appendLog("ERROR: \(error.localizedDescription)")
            }

            await refreshMetrics()
        }
    }

    /// Runs Qwen 0.5B -> Llama 1B -> Gemma 1B sequentially in one session without restarting,
    /// validating real MLX Metal LRU eviction & cache reclaim under the iOS residency budget (#498).
    public func runSequentialSwitchTest() {
        guard !isGenerating else { return }
        isGenerating = true
        generatedOutput = ""
        sequentialSwitchResults = []
        downloadProgress = 0

        let presets = MLXModelSpec.allPresets
        let prompt = "Reply in 1 short sentence: what is Apple Silicon unified memory?"

        Task {
            defer {
                isGenerating = false
            }

            var peakFootprint: UInt64 = 0
            var peakMLXActive: UInt64 = 0
            var completedCount = 0

            appendLog("[SWITCH TEST] Starting 3-model sequential switch (maxResident=\(Self.formatBytes(policy.maxResidentModelBytes)))")

            for (index, spec) in presets.enumerated() {
                selectedSpec = spec
                downloadProgress = 0
                let stepLabel = "\(index + 1)/\(presets.count) \(spec.displayName)"
                lastStatus = "[Switch \(stepLabel)] Requesting lease..."
                appendLog("[SWITCH \(index + 1)/\(presets.count)] Requesting lease: \(spec.id)")

                let handle = modelHandle(for: spec)
                do {
                    let text = try await watchdog.withModelLease(handle) { context in
                        await handle.setInUse(true)
                        do {
                            let kvPolicy = await self.watchdog.currentKVCacheRecommendation
                            let params = Self.makeGenerateParameters(for: kvPolicy, maxTokens: 48)
                            self.lastStatus = "[Switch \(stepLabel)] Loading weights..."

                            let container = try await handle.loadIfNeeded { fraction in
                                Task { @MainActor [weak self] in
                                    self?.downloadProgress = fraction
                                }
                            }

                            self.downloadProgress = 1.0
                            self.lastStatus = "[Switch \(stepLabel)] Generating..."
                            await self.refreshMetrics()
                            peakFootprint = max(peakFootprint, self.footprintBytes)
                            peakMLXActive = max(peakMLXActive, self.mlxActiveBytes)

                            let session = ChatSession(container, generateParameters: params)
                            var output = ""
                            for try await chunk in session.streamResponse(to: prompt) {
                                if context.shouldStopGenerating {
                                    self.appendLog("[SWITCH \(index + 1)/\(presets.count)] Early-stop (\(context.stopReason?.rawValue ?? "unknown"))")
                                    break
                                }
                                output += chunk
                                self.generatedOutput = "[\(spec.displayName)]\n\(output)"
                            }

                            await self.refreshMetrics()
                            peakFootprint = max(peakFootprint, self.footprintBytes)
                            peakMLXActive = max(peakMLXActive, self.mlxActiveBytes)
                            await handle.setInUse(false)
                            return output
                        } catch {
                            await handle.setInUse(false)
                            throw error
                        }
                    }

                    completedCount += 1
                    await refreshMetrics()
                    let summary = "[PASS] \(index + 1)/\(presets.count) \(spec.id): \(text.count) chars | FP=\(Self.formatBytes(footprintBytes)), MLX active=\(Self.formatBytes(mlxActiveBytes)), cache=\(Self.formatBytes(mlxCacheBytes)), resident=\(residentModelIDs.count) (\(Self.formatBytes(residentModelBytes)))"
                    sequentialSwitchResults.append(summary)
                    appendLog(summary)
                } catch let err as JetsamGuardError {
                    let summary = "[BLOCKED] \(index + 1)/\(presets.count) \(spec.id): [\(err.code)] \(err.remediation)"
                    sequentialSwitchResults.append(summary)
                    appendLog(summary)
                } catch {
                    let summary = "[ERROR] \(index + 1)/\(presets.count) \(spec.id): \(error.localizedDescription)"
                    sequentialSwitchResults.append(summary)
                    appendLog(summary)
                }
            }

            await refreshMetrics()
            let evictedCount = await countUnloadedHandles()
            let finalLine = "Summary: completed=\(completedCount)/\(presets.count), autoEvicted=\(evictedCount), peakFP=\(Self.formatBytes(peakFootprint)), peakMLXActive=\(Self.formatBytes(peakMLXActive)), finalResident=\(residentModelIDs.joined(separator: ", "))"
            sequentialSwitchResults.append(finalLine)
            appendLog("[SWITCH TEST] \(finalLine)")
            lastStatus = "Switch test done (\(completedCount)/\(presets.count)). Tap Copy Report."
        }
    }

    private func countUnloadedHandles() async -> Int {
        var total = 0
        for handle in handles.values {
            total += await handle.unloadCount
        }
        return total
    }

    /// Fires a real `UIApplication.didReceiveMemoryWarningNotification` to verify live MLX weight/cache eviction.
    public func triggerMemoryWarning() {
        appendLog("Posting UIApplication.didReceiveMemoryWarningNotification...")
        #if canImport(UIKit)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #else
        Task { await watchdog.handleMemoryWarning() }
        #endif
    }

    public func buildClipboardReport() -> String {
        let switchBlock: String
        if sequentialSwitchResults.isEmpty {
            switchBlock = ""
        } else {
            switchBlock = "\n--- 3-Model Sequential Switch (#498) ---\n" + sequentialSwitchResults.joined(separator: "\n")
        }

        let header = """
        === JetsamGuard Real MLX LLM Report (iPhone 14 Pro) ===
        Model: \(selectedSpec.id)
        Physical RAM: \(Self.formatBytes(physicalMemoryBytes))
        phys_footprint: \(Self.formatBytes(footprintBytes))
        os_proc_available_memory: \(Self.formatBytes(availableHeadroomBytes)) (\(headroomPercent)%)
        MLX activeMemory: \(Self.formatBytes(mlxActiveBytes))
        MLX cacheMemory / limit: \(Self.formatBytes(mlxCacheBytes)) / \(Self.formatBytes(mlxCacheLimitBytes))
        Pressure: \(pressureLevel.description) | Thermal: \(thermalLevel.description)
        KV Recommendation: \(kvRecommendation.description)
        Resident Models: \(residentModelIDs.joined(separator: ", ")) (\(Self.formatBytes(residentModelBytes)))
        Output Preview: \(generatedOutput.prefix(160))\(switchBlock)
        --- Recent Events ---
        """
        return header + "\n" + eventLogs.prefix(35).joined(separator: "\n")
    }

    private func modelHandle(for spec: MLXModelSpec) -> MLXManagedModel {
        if let existing = handles[spec.id] {
            return existing
        }
        let created = MLXManagedModel(spec: spec)
        handles[spec.id] = created
        return created
    }

    private static func makeGenerateParameters(for kv: KVCacheRecommendation, maxTokens: Int = 160) -> GenerateParameters {
        switch kv {
        case .unbounded:
            return GenerateParameters(maxTokens: maxTokens, temperature: 0.6)
        case let .quantized(bits):
            return GenerateParameters(maxTokens: maxTokens, kvBits: bits, temperature: 0.6)
        case let .rotating(kvMaxTokens):
            return GenerateParameters(maxTokens: maxTokens, maxKVSize: kvMaxTokens, kvBits: 4, temperature: 0.6)
        case .suspendLocal:
            return GenerateParameters(maxTokens: min(maxTokens, 64), maxKVSize: 1024, kvBits: 4, temperature: 0.6)
        }
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        eventLogs.insert("[\(formatter.string(from: Date()))] \(message)", at: 0)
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
            return "MLX CACHE LIMIT -> \(formatBytes(newBytes)) (\(reason))"
        case let .cacheCleared(reason, prev):
            return "MLX CLEAR CACHE (\(reason), prev \(formatBytes(prev)))"
        case let .modelRegistered(id, bytes, total):
            return "REGISTERED \(id) (\(formatBytes(bytes)), total \(formatBytes(total)))"
        case let .modelFootprintReconciled(id, previous, measured, total):
            return "RECONCILED \(id) (\(formatBytes(previous)) -> \(formatBytes(measured)), total \(formatBytes(total)))"
        case let .modelEvicted(id, freed, reason):
            return "EVICTED \(id) (freed \(formatBytes(freed)), \(reason))"
        case let .modelEvictionDeferred(id, leases, reason):
            return "DEFERRED EVICTION \(id) (leases=\(leases), \(reason))"
        case let .leaseStopRequested(id, _, reason):
            return "EARLY STOP \(id) (\(reason.rawValue))"
        case let .admissionRejected(id, code, _):
            return "REJECTED \(id) [\(code)]"
        case let .thermalThrottlingEngaged(level, slots, kv):
            return "THERMAL \(level) (slots=\(slots), kv=\(kv))"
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
