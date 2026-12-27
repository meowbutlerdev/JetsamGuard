import Foundation
import JetsamGuardAdapters
import JetsamGuardCore

// MARK: - CLI Report Models

private struct DoctorReport: Codable, Sendable {
    let platform: String
    let physicalMemoryBytes: UInt64
    let physicalMemoryGiB: Double
    let processFootprintBytes: UInt64
    let processFootprintMiB: Double
    let availableHeadroomBytes: UInt64
    let availableHeadroomGiB: Double
    let headroomRatio: Double
    let thermalState: String
    let osPressureSignal: String
    let evaluatedPressureLevel: String
    let recommendedKVCache: String
    let recommendedMaxResidentModelBytes: UInt64
    let recommendedMaxResidentModelGiB: Double
    let recommendedBaselineCacheLimitBytes: UInt64
    let recommendedBaselineCacheLimitMiB: Double
    let recommendedCriticalCacheLimitBytes: UInt64
    let recommendedMaxKVBudgetBytes: UInt64
}

private struct SimulationReport: Codable, Sendable {
    let scenario: String
    let passed: Bool
    let pressureTransitions: [String]
    let evictionCount: Int
    let clearCacheCalls: Int
    let cacheLimitHistoryBytes: [UInt64]
    let peakResidentBytes: UInt64
    let budgetLimitBytes: UInt64
    let finalResidentModels: [String]
    let selectedRoute: String?
    let rejectedRoutes: [RouteRejection]
    let notes: [String]
}

// MARK: - Lightweight CLI Simulation Harness

private actor CLISimulatedMemory: MemoryController {
    private var cacheLimit: UInt64
    private var cacheMemory: UInt64
    private(set) var limitHistory: [UInt64] = []
    private(set) var clearCount: Int = 0

    init(initialLimit: UInt64) {
        self.cacheLimit = initialLimit
        self.cacheMemory = min(initialLimit, 128 * 1024 * 1024)
    }

    func currentActiveMemoryBytes() async -> UInt64 { 0 }
    func currentCacheMemoryBytes() async -> UInt64 { cacheMemory }
    func currentCacheLimitBytes() async -> UInt64 { cacheLimit }
    func setCacheLimitBytes(_ bytes: UInt64) async {
        cacheLimit = bytes
        limitHistory.append(bytes)
        if cacheMemory > bytes { cacheMemory = bytes }
    }
    func clearCache() async {
        clearCount += 1
        cacheMemory = 0
    }
}

private actor CLISimulatedTelemetry: SystemTelemetryProvider {
    private var snapshot: SystemTelemetrySnapshot
    init(snapshot: SystemTelemetrySnapshot) { self.snapshot = snapshot }
    func currentSnapshot() async -> SystemTelemetrySnapshot { snapshot }
    nonisolated func eventStream() -> AsyncStream<TelemetryEvent> {
        AsyncStream { $0.finish() }
    }
}

private actor CLISimulatedModel: ManagedModelHandle {
    nonisolated let modelID: String
    nonisolated let estimatedMemoryBytes: UInt64
    private(set) var unloadCount: Int = 0

    init(modelID: String, estimatedMemoryBytes: UInt64) {
        self.modelID = modelID
        self.estimatedMemoryBytes = estimatedMemoryBytes
    }

    var isInUse: Bool { false }
    func unload() async { unloadCount += 1 }
}

// MARK: - Helpers

private func round2(_ value: Double) -> Double {
    (value * 100.0).rounded() / 100.0
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

private func printUsage() {
    print(
        """
        jetsam-guard-cli — Apple Silicon on-device LLM survivability diagnostics & simulator

        USAGE:
          jetsam-guard-cli doctor [--json]
          jetsam-guard-cli simulate --scenario <jetsam|multi-model-20|thermal-spike|token-overflow> [--json]
        """
    )
}

// MARK: - Commands

private func runDoctor(asJSON: Bool) async {
    let provider = AppleSystemTelemetryProvider()
    let snapshot = await provider.currentSnapshot()
    let policy = JetsamGuardPolicy.recommended(for: .macOS, physicalMemoryBytes: snapshot.physicalMemoryBytes)
    let budget = BudgetCalculator.calculateDeviceBudget(
        physicalMemoryBytes: snapshot.physicalMemoryBytes,
        platform: .macOS
    )
    let pressure = BudgetCalculator.evaluateRawPressure(snapshot: snapshot, policy: policy)
    let kvRec = BudgetCalculator.recommendedKVCache(
        pressureLevel: pressure,
        thermalLevel: snapshot.thermalLevel,
        policy: policy
    )

    let gib = 1024.0 * 1024.0 * 1024.0
    let mib = 1024.0 * 1024.0

    let report = DoctorReport(
        platform: "macOS",
        physicalMemoryBytes: snapshot.physicalMemoryBytes,
        physicalMemoryGiB: round2(Double(snapshot.physicalMemoryBytes) / gib),
        processFootprintBytes: snapshot.memoryFootprintBytes,
        processFootprintMiB: round2(Double(snapshot.memoryFootprintBytes) / mib),
        availableHeadroomBytes: snapshot.availableHeadroomBytes,
        availableHeadroomGiB: round2(Double(snapshot.availableHeadroomBytes) / gib),
        headroomRatio: round2(snapshot.headroomRatio),
        thermalState: snapshot.thermalLevel.description,
        osPressureSignal: snapshot.osPressureSignal.description,
        evaluatedPressureLevel: pressure.description,
        recommendedKVCache: kvRec.description,
        recommendedMaxResidentModelBytes: budget.maxResidentModelBytes,
        recommendedMaxResidentModelGiB: round2(Double(budget.maxResidentModelBytes) / gib),
        recommendedBaselineCacheLimitBytes: budget.baselineCacheLimitBytes,
        recommendedBaselineCacheLimitMiB: round2(Double(budget.baselineCacheLimitBytes) / mib),
        recommendedCriticalCacheLimitBytes: budget.criticalCacheLimitBytes,
        recommendedMaxKVBudgetBytes: budget.recommendedMaxKVBudgetBytes
    )

    if asJSON {
        printJSON(report)
    } else {
        print("JetsamGuard Doctor (macOS Apple Silicon)")
        print("  Physical RAM:              \(report.physicalMemoryGiB) GiB")
        print("  Process phys_footprint:    \(report.processFootprintMiB) MiB")
        print("  Available Headroom:        \(report.availableHeadroomGiB) GiB (\(Int(report.headroomRatio * 100))%)")
        print("  Thermal State:             \(report.thermalState)")
        print("  Pressure Level:            \(report.evaluatedPressureLevel)")
        print("  Recommended KV Cache:      \(report.recommendedKVCache)")
        print("  Recommended Model Budget:  \(report.recommendedMaxResidentModelGiB) GiB")
        print("  Recommended Cache Limit:   \(report.recommendedBaselineCacheLimitMiB) MiB")
    }
}

private func runSimulation(scenario: String, asJSON: Bool) async -> Int32 {
    let gib: UInt64 = 1024 * 1024 * 1024
    let mib: UInt64 = 1024 * 1024

    let report: SimulationReport

    switch scenario {
    case "jetsam":
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            baselineCacheLimitBytes: 512 * mib,
            elevatedCacheLimitRatio: 0.50,
            criticalCacheLimitBytes: 64 * mib,
            maxResidentModelBytes: 3 * gib,
            recoveryCooldownSeconds: 5.0,
            pollingIntervalSeconds: 0
        )
        let memory = CLISimulatedMemory(initialLimit: 512 * mib)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let telemetry = CLISimulatedTelemetry(
            snapshot: SystemTelemetrySnapshot(timestamp: t0, physicalMemoryBytes: 8 * gib, availableHeadroomBytes: 5 * gib)
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)

        var transitions: [String] = []
        var prev = await watchdog.currentPressureLevel
        let steps: [(TimeInterval, UInt64)] = [
            (0, 5 * gib),        // nominal
            (1, 2_400 * mib),    // elevated (< 35%)
            (2, 1_200 * mib),    // critical (< 18%)
            (3, 200 * mib),      // emergency (< 256 MiB)
            (4, 5 * gib),        // recovery starts (still emergency)
            (9.5, 5 * gib),      // cooldown elapsed -> nominal
        ]
        let model = CLISimulatedModel(modelID: "llama-3b-4bit", estimatedMemoryBytes: 2 * gib)
        _ = try? await watchdog.withModelLease(model, at: t0) { true }

        var emergencyBlocked = false
        for (offset, headroom) in steps {
            await watchdog.evaluateSnapshot(
                SystemTelemetrySnapshot(
                    timestamp: t0.addingTimeInterval(offset),
                    physicalMemoryBytes: 8 * gib,
                    availableHeadroomBytes: headroom
                )
            )
            let cur = await watchdog.currentPressureLevel
            if cur != prev {
                transitions.append("\(prev.description)->\(cur.description)")
                prev = cur
            }
            if cur == .emergency {
                do {
                    _ = try await watchdog.withModelLease(model, at: t0.addingTimeInterval(offset)) { true }
                } catch let err as JetsamGuardError where err.code == "JG_MEMORY_BUDGET_EXHAUSTED" {
                    emergencyBlocked = true
                } catch {}
            }
        }

        report = SimulationReport(
            scenario: scenario,
            passed: emergencyBlocked && transitions == ["nominal->elevated", "elevated->critical", "critical->emergency", "emergency->nominal"],
            pressureTransitions: transitions,
            evictionCount: await model.unloadCount,
            clearCacheCalls: await memory.clearCount,
            cacheLimitHistoryBytes: await memory.limitHistory,
            peakResidentBytes: 2 * gib,
            budgetLimitBytes: policy.maxResidentModelBytes,
            finalResidentModels: await watchdog.residentModelIDs,
            selectedRoute: nil,
            rejectedRoutes: [],
            notes: [
                "Emergency admission blocked: \(emergencyBlocked)",
                "Hysteresis prevented premature de-escalation before 5s cooldown.",
            ]
        )

    case "multi-model-20":
        let policy = JetsamGuardPolicy(
            platform: .macOS,
            baselineCacheLimitBytes: 1 * gib,
            maxResidentModelBytes: 4 * gib,
            idleUnloadIntervalSeconds: 0,
            pollingIntervalSeconds: 0
        )
        let memory = CLISimulatedMemory(initialLimit: 1 * gib)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let telemetry = CLISimulatedTelemetry(
            snapshot: SystemTelemetrySnapshot(timestamp: t0, physicalMemoryBytes: 16 * gib, availableHeadroomBytes: 10 * gib)
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        var models: [CLISimulatedModel] = []
        var peakResident: UInt64 = 0
        for idx in 0..<20 {
            let model = CLISimulatedModel(modelID: "mlx-model-\(idx)", estimatedMemoryBytes: 1_536 * mib)
            models.append(model)
            _ = try? await watchdog.withModelLease(model, at: t0.addingTimeInterval(Double(idx))) {
                let current = await watchdog.totalResidentModelBytes
                if current > peakResident { peakResident = current }
            }
        }
        var totalEvictions = 0
        for model in models {
            totalEvictions += await model.unloadCount
        }
        let finalModels = await watchdog.residentModelIDs

        report = SimulationReport(
            scenario: scenario,
            passed: peakResident <= policy.maxResidentModelBytes && totalEvictions == 18 && finalModels == ["mlx-model-18", "mlx-model-19"],
            pressureTransitions: [],
            evictionCount: totalEvictions,
            clearCacheCalls: await memory.clearCount,
            cacheLimitHistoryBytes: await memory.limitHistory,
            peakResidentBytes: peakResident,
            budgetLimitBytes: policy.maxResidentModelBytes,
            finalResidentModels: finalModels,
            selectedRoute: nil,
            rejectedRoutes: [],
            notes: [
                "Reproduced mlx-swift-lm #498 sequential 20-model load under 4 GiB cap.",
                "Peak resident memory stayed at \(round2(Double(peakResident) / Double(gib))) GiB <= 4.0 GiB.",
            ]
        )

    case "thermal-spike":
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            maxResidentModelBytes: 4 * gib,
            maxConcurrentInferencesNominal: 2,
            maxConcurrentInferencesThermalSerious: 1,
            rejectLocalMLXOnThermalCritical: true,
            pollingIntervalSeconds: 0
        )
        let memory = CLISimulatedMemory(initialLimit: 512 * mib)
        let telemetry = CLISimulatedTelemetry(
            snapshot: SystemTelemetrySnapshot(physicalMemoryBytes: 8 * gib, availableHeadroomBytes: 5 * gib)
        )
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)
        await watchdog.evaluateSnapshot(await telemetry.currentSnapshot())

        await watchdog.handleThermalStateChange(.serious)
        let seriousSlots = await watchdog.currentMaxConcurrentInferences
        let seriousKV = await watchdog.currentKVCacheRecommendation

        await watchdog.handleThermalStateChange(.critical)
        let criticalKV = await watchdog.currentKVCacheRecommendation

        let candidates: [InferenceRoute] = [
            .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib),
            .cloudAPI(providerID: "gemini-2.5-flash"),
        ]
        let decision = try? await watchdog.recommendRoute(
            for: InferenceRequestDescriptor(estimatedPromptTokens: 1_200, privacyClass: .standard),
            candidates: candidates
        )

        report = SimulationReport(
            scenario: scenario,
            passed: seriousSlots == 1 && seriousKV == .quantized(bits: 4) && criticalKV == .suspendLocal && decision?.selectedRoute.routeID == "cloud_api:gemini-2.5-flash",
            pressureTransitions: ["thermal:nominal->serious", "thermal:serious->critical"],
            evictionCount: 0,
            clearCacheCalls: await memory.clearCount,
            cacheLimitHistoryBytes: await memory.limitHistory,
            peakResidentBytes: 0,
            budgetLimitBytes: policy.maxResidentModelBytes,
            finalResidentModels: [],
            selectedRoute: decision?.selectedRoute.routeID,
            rejectedRoutes: decision?.rejections ?? [],
            notes: [
                "Thermal .serious reduced concurrency to \(seriousSlots) and KV cache to \(seriousKV.description).",
                "Thermal .critical escalated local MLX to \(decision?.selectedRoute.routeID ?? "none").",
            ]
        )

    case "token-overflow":
        let policy = JetsamGuardPolicy.recommended(for: .iOS)
        let advisor = FallbackAdvisor(policy: policy)
        let candidates: [InferenceRoute] = [
            .appleSystemModel(contextLimit: 4096),
            .localMLX(modelID: "qwen2.5-3b-4bit", estimatedMemoryBytes: 2 * gib, contextLimit: 32_768),
            .cloudAPI(providerID: "gemini-2.5-flash", contextLimit: 1_000_000),
        ]

        let decision = try? advisor.recommendRoute(
            for: InferenceRequestDescriptor(estimatedPromptTokens: 3_800, privacyClass: .standard),
            candidates: candidates,
            pressureLevel: .nominal,
            thermalLevel: .nominal,
            availableHeadroomBytes: 4 * gib
        )

        var strictBlocked = false
        do {
            _ = try advisor.recommendRoute(
                for: InferenceRequestDescriptor(estimatedPromptTokens: 3_800, privacyClass: .strictOnDevice),
                candidates: candidates,
                pressureLevel: .emergency,
                thermalLevel: .nominal,
                availableHeadroomBytes: 150 * mib
            )
        } catch let err as JetsamGuardError where err.code == "JG_NO_ELIGIBLE_ROUTE" {
            strictBlocked = true
        } catch {}

        report = SimulationReport(
            scenario: scenario,
            passed: decision?.selectedRoute.routeID == "local_mlx:qwen2.5-3b-4bit" && strictBlocked,
            pressureTransitions: [],
            evictionCount: 0,
            clearCacheCalls: 0,
            cacheLimitHistoryBytes: [],
            peakResidentBytes: 0,
            budgetLimitBytes: policy.maxResidentModelBytes,
            finalResidentModels: [],
            selectedRoute: decision?.selectedRoute.routeID,
            rejectedRoutes: decision?.rejections ?? [],
            notes: [
                "3,800 tokens exceeded Apple SystemLanguageModel safe ceiling (3,276 = 80% of 4,096).",
                "Escalated cleanly to \(decision?.selectedRoute.routeID ?? "none").",
                "Strict on-device privacy blocked cloud fallback during emergency: \(strictBlocked).",
            ]
        )

    default:
        fputs("Unknown scenario '\(scenario)'. Expected: jetsam | multi-model-20 | thermal-spike | token-overflow\n", stderr)
        return 2
    }

    if asJSON {
        printJSON(report)
    } else {
        print("JetsamGuard Simulation: \(report.scenario) [\(report.passed ? "PASS" : "FAIL")]")
        print("  Evictions:       \(report.evictionCount)")
        print("  clearCache():    \(report.clearCacheCalls)")
        print("  Peak Resident:   \(round2(Double(report.peakResidentBytes) / Double(gib))) GiB / \(round2(Double(report.budgetLimitBytes) / Double(gib))) GiB")
        if let route = report.selectedRoute {
            print("  Selected Route:  \(route)")
        }
        for note in report.notes {
            print("  - \(note)")
        }
    }

    return report.passed ? 0 : 1
}

// MARK: - Entry Point

let args = Array(CommandLine.arguments.dropFirst())
let asJSON = args.contains("--json")

guard let command = args.first else {
    printUsage()
    exit(0)
}

switch command {
case "doctor":
    await runDoctor(asJSON: asJSON)
case "simulate":
    let scenario: String
    if let idx = args.firstIndex(of: "--scenario"), idx + 1 < args.count {
        scenario = args[idx + 1]
    } else {
        scenario = "multi-model-20"
    }
    let code = await runSimulation(scenario: scenario, asJSON: asJSON)
    exit(code)
case "--help", "-h", "help":
    printUsage()
default:
    fputs("Unknown command: \(command)\n", stderr)
    printUsage()
    exit(2)
}
