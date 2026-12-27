import Foundation

/// Target Apple platform class used to derive default memory budgets.
public enum DevicePlatformClass: String, Sendable, Codable, Hashable, CaseIterable {
    case iOS
    case macOS
    case custom
}

/// Configuration policy governing memory budgets, pressure thresholds, hysteresis, thermal limits, and lifecycle behavior.
public struct JetsamGuardPolicy: Sendable, Codable, Equatable {
    public var platform: DevicePlatformClass

    /// Baseline MLX GPU/buffer cache limit under `.nominal` pressure.
    public var baselineCacheLimitBytes: UInt64

    /// Multiplier applied to `baselineCacheLimitBytes` when pressure reaches `.elevated` (default 0.50).
    public var elevatedCacheLimitRatio: Double

    /// Hard cap for cache limit under `.critical` pressure (default 64 MiB).
    public var criticalCacheLimitBytes: UInt64

    /// Maximum combined estimated memory of simultaneously resident models.
    public var maxResidentModelBytes: UInt64

    /// Headroom ratio below which pressure escalates to `.elevated` (default 0.35).
    public var elevatedHeadroomRatioThreshold: Double

    /// Headroom ratio below which pressure escalates to `.critical` (default 0.18).
    public var criticalHeadroomRatioThreshold: Double

    /// Headroom ratio below which pressure escalates to `.emergency` (default 0.10).
    public var emergencyHeadroomRatioThreshold: Double

    /// Absolute headroom bytes below which pressure escalates to `.emergency` regardless of ratio (default 256 MiB).
    public var emergencyAbsoluteHeadroomBytes: UInt64

    /// Minimum duration raw pressure must remain lower before de-escalating (prevents flapping).
    public var recoveryCooldownSeconds: TimeInterval

    /// Idle duration after last lease release before automatic model unload (default 120s).
    public var idleUnloadIntervalSeconds: TimeInterval

    /// Whether to immediately invoke `clearCache()` upon entering background.
    public var clearCacheOnBackground: Bool

    /// Whether to immediately unload all idle models upon entering background.
    public var unloadIdleModelsOnBackground: Bool

    /// Maximum concurrent local inferences allowed under `.nominal`/`.fair` thermal state.
    public var maxConcurrentInferencesNominal: Int

    /// Maximum concurrent local inferences allowed under `.serious` thermal state.
    public var maxConcurrentInferencesThermalSerious: Int

    /// Whether `.critical` thermal state blocks new local MLX inference and triggers fallback.
    public var rejectLocalMLXOnThermalCritical: Bool

    /// Hard token context window for Apple `SystemLanguageModel` (default 4,096).
    public var systemModelTokenLimit: Int

    /// Safety ratio applied to `systemModelTokenLimit` before escalating (default 0.80 -> 3,276 tokens).
    public var systemModelSafetyRatio: Double

    /// Additional safety margin required beyond a model's estimated bytes before admitting a load.
    public var modelLoadSafetyMarginBytes: UInt64

    /// KV cache recommendation at `.nominal` pressure.
    public var nominalKVCacheRecommendation: KVCacheRecommendation

    /// KV cache recommendation at `.elevated` pressure.
    public var elevatedKVCacheRecommendation: KVCacheRecommendation

    /// KV cache recommendation at `.critical` pressure.
    public var criticalKVCacheRecommendation: KVCacheRecommendation

    /// Background polling interval for telemetry snapshots (seconds).
    public var pollingIntervalSeconds: TimeInterval

    /// Whether `withModelLease` automatically reconciles a newly loaded model's residency footprint
    /// using the measured `MemoryController.currentActiveMemoryBytes()` delta.
    public var reconcileMeasuredFootprint: Bool

    public init(
        platform: DevicePlatformClass = .iOS,
        baselineCacheLimitBytes: UInt64 = 512 * 1024 * 1024,
        elevatedCacheLimitRatio: Double = 0.50,
        criticalCacheLimitBytes: UInt64 = 64 * 1024 * 1024,
        maxResidentModelBytes: UInt64 = 3 * 1024 * 1024 * 1024,
        elevatedHeadroomRatioThreshold: Double = 0.35,
        criticalHeadroomRatioThreshold: Double = 0.18,
        emergencyHeadroomRatioThreshold: Double = 0.10,
        emergencyAbsoluteHeadroomBytes: UInt64 = 256 * 1024 * 1024,
        recoveryCooldownSeconds: TimeInterval = 5.0,
        idleUnloadIntervalSeconds: TimeInterval = 120.0,
        clearCacheOnBackground: Bool = true,
        unloadIdleModelsOnBackground: Bool = true,
        maxConcurrentInferencesNominal: Int = 2,
        maxConcurrentInferencesThermalSerious: Int = 1,
        rejectLocalMLXOnThermalCritical: Bool = true,
        systemModelTokenLimit: Int = 4096,
        systemModelSafetyRatio: Double = 0.80,
        modelLoadSafetyMarginBytes: UInt64 = 256 * 1024 * 1024,
        nominalKVCacheRecommendation: KVCacheRecommendation = .unbounded,
        elevatedKVCacheRecommendation: KVCacheRecommendation = .quantized(bits: 4),
        criticalKVCacheRecommendation: KVCacheRecommendation = .rotating(maxTokens: 2048),
        pollingIntervalSeconds: TimeInterval = 1.0,
        reconcileMeasuredFootprint: Bool = true
    ) {
        self.platform = platform
        self.baselineCacheLimitBytes = baselineCacheLimitBytes
        self.elevatedCacheLimitRatio = elevatedCacheLimitRatio
        self.criticalCacheLimitBytes = criticalCacheLimitBytes
        self.maxResidentModelBytes = maxResidentModelBytes
        self.elevatedHeadroomRatioThreshold = elevatedHeadroomRatioThreshold
        self.criticalHeadroomRatioThreshold = criticalHeadroomRatioThreshold
        self.emergencyHeadroomRatioThreshold = emergencyHeadroomRatioThreshold
        self.emergencyAbsoluteHeadroomBytes = emergencyAbsoluteHeadroomBytes
        self.recoveryCooldownSeconds = recoveryCooldownSeconds
        self.idleUnloadIntervalSeconds = idleUnloadIntervalSeconds
        self.clearCacheOnBackground = clearCacheOnBackground
        self.unloadIdleModelsOnBackground = unloadIdleModelsOnBackground
        self.maxConcurrentInferencesNominal = max(1, maxConcurrentInferencesNominal)
        self.maxConcurrentInferencesThermalSerious = max(1, maxConcurrentInferencesThermalSerious)
        self.rejectLocalMLXOnThermalCritical = rejectLocalMLXOnThermalCritical
        self.systemModelTokenLimit = systemModelTokenLimit
        self.systemModelSafetyRatio = systemModelSafetyRatio
        self.modelLoadSafetyMarginBytes = modelLoadSafetyMarginBytes
        self.nominalKVCacheRecommendation = nominalKVCacheRecommendation
        self.elevatedKVCacheRecommendation = elevatedKVCacheRecommendation
        self.criticalKVCacheRecommendation = criticalKVCacheRecommendation
        self.pollingIntervalSeconds = pollingIntervalSeconds
        self.reconcileMeasuredFootprint = reconcileMeasuredFootprint
    }

    /// Safe prompt token threshold for Apple's on-device `SystemLanguageModel`.
    public var systemModelSafeTokenThreshold: Int {
        Int(Double(systemModelTokenLimit) * systemModelSafetyRatio)
    }

    /// Returns a recommended baseline policy tuned for the given platform and optional physical memory size.
    public static func recommended(
        for platform: DevicePlatformClass,
        physicalMemoryBytes: UInt64? = nil
    ) -> JetsamGuardPolicy {
        let defaultRAM: UInt64
        switch platform {
        case .iOS:
            defaultRAM = physicalMemoryBytes ?? (8 * 1024 * 1024 * 1024)
        case .macOS:
            defaultRAM = physicalMemoryBytes ?? (16 * 1024 * 1024 * 1024)
        case .custom:
            defaultRAM = physicalMemoryBytes ?? (8 * 1024 * 1024 * 1024)
        }

        let budget = BudgetCalculator.calculateDeviceBudget(
            physicalMemoryBytes: defaultRAM,
            platform: platform
        )

        return JetsamGuardPolicy(
            platform: platform,
            baselineCacheLimitBytes: budget.baselineCacheLimitBytes,
            elevatedCacheLimitRatio: 0.50,
            criticalCacheLimitBytes: budget.criticalCacheLimitBytes,
            maxResidentModelBytes: budget.maxResidentModelBytes,
            elevatedHeadroomRatioThreshold: 0.35,
            criticalHeadroomRatioThreshold: 0.18,
            emergencyHeadroomRatioThreshold: 0.10,
            emergencyAbsoluteHeadroomBytes: platform == .macOS ? (512 * 1024 * 1024) : (256 * 1024 * 1024),
            recoveryCooldownSeconds: 5.0,
            idleUnloadIntervalSeconds: 120.0,
            clearCacheOnBackground: true,
            unloadIdleModelsOnBackground: true,
            maxConcurrentInferencesNominal: platform == .macOS ? 4 : 2,
            maxConcurrentInferencesThermalSerious: 1,
            rejectLocalMLXOnThermalCritical: true,
            systemModelTokenLimit: 4096,
            systemModelSafetyRatio: 0.80,
            modelLoadSafetyMarginBytes: platform == .macOS ? (512 * 1024 * 1024) : (256 * 1024 * 1024),
            nominalKVCacheRecommendation: .unbounded,
            elevatedKVCacheRecommendation: .quantized(bits: 4),
            criticalKVCacheRecommendation: .rotating(maxTokens: 2048),
            pollingIntervalSeconds: 1.0
        )
    }
}
