import Foundation

/// Calculated safe memory budgets for an Apple Silicon device.
public struct DeviceBudget: Sendable, Codable, Equatable {
    public let physicalMemoryBytes: UInt64
    public let maxResidentModelBytes: UInt64
    public let baselineCacheLimitBytes: UInt64
    public let criticalCacheLimitBytes: UInt64
    public let recommendedMaxKVBudgetBytes: UInt64

    public init(
        physicalMemoryBytes: UInt64,
        maxResidentModelBytes: UInt64,
        baselineCacheLimitBytes: UInt64,
        criticalCacheLimitBytes: UInt64,
        recommendedMaxKVBudgetBytes: UInt64
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.maxResidentModelBytes = maxResidentModelBytes
        self.baselineCacheLimitBytes = baselineCacheLimitBytes
        self.criticalCacheLimitBytes = criticalCacheLimitBytes
        self.recommendedMaxKVBudgetBytes = recommendedMaxKVBudgetBytes
    }
}

/// Pure, deterministic calculator for device memory budgets, raw pressure evaluation,
/// cache limit scaling, and KV cache degradation recommendations.
public enum BudgetCalculator: Sendable {
    private static let mib: UInt64 = 1024 * 1024
    private static let gib: UInt64 = 1024 * 1024 * 1024

    /// Derives conservative, Jetsam-safe memory budgets from physical RAM and platform class.
    public static func calculateDeviceBudget(
        physicalMemoryBytes: UInt64,
        platform: DevicePlatformClass,
        availableHeadroomBytes: UInt64? = nil
    ) -> DeviceBudget {
        let effectiveBase = availableHeadroomBytes.map { min(physicalMemoryBytes, $0) } ?? physicalMemoryBytes

        switch platform {
        case .iOS, .custom:
            // On iOS, Jetsam typically caps apps well below physical RAM (~45-55% on 8GB+ devices, lower on 4-6GB).
            let residentRatio: Double = physicalMemoryBytes >= 8 * gib ? 0.38 : 0.30
            let maxResident = max(512 * mib, UInt64(Double(effectiveBase) * residentRatio))
            let baselineCache = min(512 * mib, max(64 * mib, UInt64(Double(maxResident) * 0.16)))
            let criticalCache: UInt64 = min(64 * mib, baselineCache)
            let kvBudget = max(64 * mib, UInt64(Double(maxResident) * 0.12))
            return DeviceBudget(
                physicalMemoryBytes: physicalMemoryBytes,
                maxResidentModelBytes: maxResident,
                baselineCacheLimitBytes: baselineCache,
                criticalCacheLimitBytes: criticalCache,
                recommendedMaxKVBudgetBytes: kvBudget
            )

        case .macOS:
            // Apple Silicon Unified Memory allows ~60-65% for ML workloads while leaving OS/WindowServer headroom.
            let residentRatio: Double = physicalMemoryBytes >= 32 * gib ? 0.62 : 0.55
            let maxResident = max(2 * gib, UInt64(Double(effectiveBase) * residentRatio))
            let baselineCache = min(4 * gib, max(256 * mib, UInt64(Double(physicalMemoryBytes) * 0.12)))
            let criticalCache: UInt64 = min(64 * mib, baselineCache)
            let kvBudget = max(256 * mib, UInt64(Double(maxResident) * 0.15))
            return DeviceBudget(
                physicalMemoryBytes: physicalMemoryBytes,
                maxResidentModelBytes: maxResident,
                baselineCacheLimitBytes: baselineCache,
                criticalCacheLimitBytes: criticalCache,
                recommendedMaxKVBudgetBytes: kvBudget
            )
        }
    }

    /// Evaluates the instantaneous (pre-hysteresis) `PressureLevel` from a telemetry snapshot and policy.
    public static func evaluateRawPressure(
        snapshot: SystemTelemetrySnapshot,
        policy: JetsamGuardPolicy
    ) -> PressureLevel {
        let ratio = snapshot.headroomRatio

        if snapshot.availableHeadroomBytes < policy.emergencyAbsoluteHeadroomBytes
            || ratio < policy.emergencyHeadroomRatioThreshold
        {
            return .emergency
        }

        if snapshot.osPressureSignal == .critical
            || ratio < policy.criticalHeadroomRatioThreshold
        {
            return .critical
        }

        if snapshot.osPressureSignal == .warning
            || ratio < policy.elevatedHeadroomRatioThreshold
        {
            return .elevated
        }

        return .nominal
    }

    /// Computes the target MLX cache limit in bytes for a given `PressureLevel`.
    public static func targetCacheLimitBytes(
        for pressureLevel: PressureLevel,
        policy: JetsamGuardPolicy
    ) -> UInt64 {
        switch pressureLevel {
        case .nominal:
            return policy.baselineCacheLimitBytes
        case .elevated:
            let scaled = UInt64(Double(policy.baselineCacheLimitBytes) * policy.elevatedCacheLimitRatio)
            return min(policy.baselineCacheLimitBytes, scaled)
        case .critical:
            return min(policy.criticalCacheLimitBytes, policy.baselineCacheLimitBytes)
        case .emergency:
            return 0
        }
    }

    /// Computes the combined KV cache recommendation from memory pressure and thermal state.
    public static func recommendedKVCache(
        pressureLevel: PressureLevel,
        thermalLevel: ThermalLevel,
        policy: JetsamGuardPolicy
    ) -> KVCacheRecommendation {
        let memoryRecommendation: KVCacheRecommendation
        switch pressureLevel {
        case .nominal:
            memoryRecommendation = policy.nominalKVCacheRecommendation
        case .elevated:
            memoryRecommendation = policy.elevatedKVCacheRecommendation
        case .critical:
            memoryRecommendation = policy.criticalKVCacheRecommendation
        case .emergency:
            memoryRecommendation = .suspendLocal
        }

        let thermalRecommendation: KVCacheRecommendation
        switch thermalLevel {
        case .nominal, .fair:
            thermalRecommendation = .unbounded
        case .serious:
            thermalRecommendation = .quantized(bits: 4)
        case .critical:
            thermalRecommendation = policy.rejectLocalMLXOnThermalCritical
                ? .suspendLocal
                : .rotating(maxTokens: 2048)
        }

        return memoryRecommendation.stricter(than: thermalRecommendation)
    }

    /// Computes the active concurrency limit under the current thermal level.
    public static func maxConcurrentInferences(
        thermalLevel: ThermalLevel,
        policy: JetsamGuardPolicy
    ) -> Int {
        switch thermalLevel {
        case .nominal, .fair:
            return policy.maxConcurrentInferencesNominal
        case .serious:
            return policy.maxConcurrentInferencesThermalSerious
        case .critical:
            return policy.rejectLocalMLXOnThermalCritical ? 0 : policy.maxConcurrentInferencesThermalSerious
        }
    }
}
