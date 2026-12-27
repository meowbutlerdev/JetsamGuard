import Foundation
import Testing
@testable import JetsamGuardCore

@Suite("Pressure State Machine & Hysteresis Tests")
struct PressureStateMachineTests {
    private let gib: UInt64 = 1024 * 1024 * 1024
    private let mib: UInt64 = 1024 * 1024

    @Test("Evaluates four pressure tiers accurately from headroom ratio, absolute bytes, and OS signal")
    func evaluatesFourPressureTiers() {
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: 8 * gib)
        let total = 8 * gib

        // Nominal: 50% headroom (4 GiB)
        let nominalSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: 4 * gib
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: nominalSnapshot, policy: policy) == .nominal)

        // Elevated: 30% headroom (< 35%)
        let elevatedSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: UInt64(Double(total) * 0.30)
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: elevatedSnapshot, policy: policy) == .elevated)

        // Elevated via OS warning even with high headroom
        let osWarningSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: 5 * gib,
            osPressureSignal: .warning
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: osWarningSnapshot, policy: policy) == .elevated)

        // Critical: 15% headroom (< 18%)
        let criticalSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: UInt64(Double(total) * 0.15)
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: criticalSnapshot, policy: policy) == .critical)

        // Critical via OS critical signal
        let osCriticalSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: 4 * gib,
            osPressureSignal: .critical
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: osCriticalSnapshot, policy: policy) == .critical)

        // Emergency via ratio (< 10%)
        let emergencyRatioSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: total,
            availableHeadroomBytes: UInt64(Double(total) * 0.08)
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: emergencyRatioSnapshot, policy: policy) == .emergency)

        // Emergency via absolute floor (< 256 MiB) even if physical RAM were small
        let emergencyAbsoluteSnapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: 1 * gib,
            availableHeadroomBytes: 200 * mib
        )
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: emergencyAbsoluteSnapshot, policy: policy) == .emergency)
    }

    @Test("Scales target cache limit monotonically down across the four pressure levels")
    func scalesTargetCacheLimitAcrossTiers() {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            baselineCacheLimitBytes: 512 * mib,
            elevatedCacheLimitRatio: 0.50,
            criticalCacheLimitBytes: 64 * mib
        )

        #expect(BudgetCalculator.targetCacheLimitBytes(for: .nominal, policy: policy) == 512 * mib)
        #expect(BudgetCalculator.targetCacheLimitBytes(for: .elevated, policy: policy) == 256 * mib)
        #expect(BudgetCalculator.targetCacheLimitBytes(for: .critical, policy: policy) == 64 * mib)
        #expect(BudgetCalculator.targetCacheLimitBytes(for: .emergency, policy: policy) == 0)
    }

    @Test("Hysteresis escalates immediately and requires cooldown before de-escalating (anti-flapping)")
    func hysteresisEscalatesImmediatelyAndPreventsFlapping() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var controller = HysteresisController(initialLevel: .nominal, recoveryCooldownSeconds: 5.0)

        // Escalation .nominal -> .critical must be immediate.
        let tEsc = controller.evaluate(rawLevel: .critical, at: t0)
        #expect(tEsc.didChange)
        #expect(tEsc.previous == .nominal)
        #expect(tEsc.current == .critical)

        // Raw drops to .nominal at t0 + 1s: recovery timer starts, level stays .critical.
        let t1 = controller.evaluate(rawLevel: .nominal, at: t0.addingTimeInterval(1.0))
        #expect(!t1.didChange)
        #expect(t1.current == .critical)

        // Raw stays .nominal at t0 + 4.9s (3.9s elapsed < 5s): still .critical.
        let t2 = controller.evaluate(rawLevel: .nominal, at: t0.addingTimeInterval(4.9))
        #expect(!t2.didChange)
        #expect(t2.current == .critical)

        // Raw flaps back to .critical at t0 + 5.0s: resets recovery timer!
        let tFlap = controller.evaluate(rawLevel: .critical, at: t0.addingTimeInterval(5.0))
        #expect(!tFlap.didChange)
        #expect(tFlap.current == .critical)

        // Raw drops to .nominal at t0 + 6.0s -> starts fresh 5s cooldown.
        _ = controller.evaluate(rawLevel: .nominal, at: t0.addingTimeInterval(6.0))
        // At t0 + 10.5s (4.5s elapsed): still .critical.
        let tBeforeCooldown = controller.evaluate(rawLevel: .nominal, at: t0.addingTimeInterval(10.5))
        #expect(!tBeforeCooldown.didChange)
        #expect(tBeforeCooldown.current == .critical)

        // At t0 + 11.0s (5.0s elapsed): recovers to .nominal!
        let tRecovered = controller.evaluate(rawLevel: .nominal, at: t0.addingTimeInterval(11.0))
        #expect(tRecovered.didChange)
        #expect(tRecovered.previous == .critical)
        #expect(tRecovered.current == .nominal)
    }

    @Test("Recommended KV cache degrades progressively with pressure and thermal state")
    func kvCacheRecommendationDegradesProperly() {
        let policy = JetsamGuardPolicy.recommended(for: .iOS)

        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .nominal, thermalLevel: .nominal, policy: policy)
                == .unbounded
        )
        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .elevated, thermalLevel: .nominal, policy: policy)
                == .quantized(bits: 4)
        )
        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .critical, thermalLevel: .nominal, policy: policy)
                == .rotating(maxTokens: 2048)
        )
        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .emergency, thermalLevel: .nominal, policy: policy)
                == .suspendLocal
        )
        // Thermal .serious forces at least .quantized(bits: 4) even when memory is .nominal.
        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .nominal, thermalLevel: .serious, policy: policy)
                == .quantized(bits: 4)
        )
        // Thermal .critical forces .suspendLocal when policy rejects local MLX on critical thermals.
        #expect(
            BudgetCalculator.recommendedKVCache(pressureLevel: .nominal, thermalLevel: .critical, policy: policy)
                == .suspendLocal
        )
    }

    @Test("Uses per-process Jetsam ceiling on iOS instead of total physical RAM for headroomRatio")
    func usesProcessMemoryLimitAsDenominatorOnIOS() {
        // Real iPhone 14 Pro metrics: 5.53 GiB physical RAM, ~3.00 GiB Jetsam ceiling (2.98 GiB free + 24 MiB footprint).
        let physical = UInt64(5.53 * Double(gib))
        let available = UInt64(2.98 * Double(gib))
        let footprint = 24 * mib
        let processLimit = available + footprint

        let snapshot = SystemTelemetrySnapshot(
            physicalMemoryBytes: physical,
            availableHeadroomBytes: available,
            memoryFootprintBytes: footprint,
            processMemoryLimitBytes: processLimit
        )

        #expect(snapshot.headroomRatio > 0.98)
        let policy = JetsamGuardPolicy.recommended(for: .iOS, physicalMemoryBytes: physical)
        #expect(BudgetCalculator.evaluateRawPressure(snapshot: snapshot, policy: policy) == .nominal)
    }

    @Test("Transient memory warning escalates to critical and recovers to nominal after hysteresis cooldown")
    func memoryWarningRecoversAfterCooldown() async {
        let policy = JetsamGuardPolicy(
            platform: .iOS,
            recoveryCooldownSeconds: 5.0,
            pollingIntervalSeconds: 0
        )
        let memory = SimulatedMemoryController(initialCacheLimitBytes: policy.baselineCacheLimitBytes)
        let t0 = Date(timeIntervalSince1970: 20_000)
        let healthySnapshot = SystemTelemetrySnapshot(
            timestamp: t0,
            physicalMemoryBytes: 6 * gib,
            availableHeadroomBytes: 3 * gib,
            memoryFootprintBytes: 32 * mib,
            processMemoryLimitBytes: 3 * gib + 32 * mib
        )
        let telemetry = SimulatedTelemetryProvider(initialSnapshot: healthySnapshot)
        let watchdog = ResourceWatchdog(policy: policy, memoryController: memory, telemetry: telemetry)

        await watchdog.evaluateSnapshot(healthySnapshot)
        #expect(await watchdog.currentPressureLevel == .nominal)

        // Memory warning forces immediate .critical.
        await watchdog.handleMemoryWarning(at: t0.addingTimeInterval(1.0))
        #expect(await watchdog.currentPressureLevel == .critical)

        // Healthy snapshot starts recovery timer at t0 + 2s (still .critical).
        await watchdog.evaluateSnapshot(
            SystemTelemetrySnapshot(
                timestamp: t0.addingTimeInterval(2.0),
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                memoryFootprintBytes: 32 * mib,
                processMemoryLimitBytes: 3 * gib + 32 * mib
            )
        )
        #expect(await watchdog.currentPressureLevel == .critical)

        // After 5s cooldown at t0 + 7.5s, recovers cleanly to .nominal.
        await watchdog.evaluateSnapshot(
            SystemTelemetrySnapshot(
                timestamp: t0.addingTimeInterval(7.5),
                physicalMemoryBytes: 6 * gib,
                availableHeadroomBytes: 3 * gib,
                memoryFootprintBytes: 32 * mib,
                processMemoryLimitBytes: 3 * gib + 32 * mib
            )
        )
        #expect(await watchdog.currentPressureLevel == .nominal)
        #expect(await memory.currentCacheLimitBytes() == policy.baselineCacheLimitBytes)
    }
}
