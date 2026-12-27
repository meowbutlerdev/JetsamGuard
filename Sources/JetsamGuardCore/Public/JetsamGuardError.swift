import Foundation

/// Extensible open-enum reason explaining why a candidate inference route was rejected by `FallbackAdvisor`.
///
/// Implemented as a `RawRepresentable` struct so new rejection reasons can be added in minor (`1.x`)
/// releases without breaking exhaustive `switch` statements in downstream apps.
public struct RouteRejectionReason: RawRepresentable, Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rawValue = try container.decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static let contextWindowExceeded = Self(rawValue: "context_window_exceeded")
    public static let memoryEmergency = Self(rawValue: "memory_emergency")
    public static let insufficientMemoryHeadroom = Self(rawValue: "insufficient_memory_headroom")
    public static let thermalCritical = Self(rawValue: "thermal_critical")
    public static let offlineRequired = Self(rawValue: "offline_required")
    public static let privacyPolicyDisallowsCloud = Self(rawValue: "privacy_policy_disallows_cloud")
    public static let toolCallingUnsupported = Self(rawValue: "tool_calling_unsupported")
    public static let systemModelUnavailable = Self(rawValue: "system_model_unavailable")
}

/// Structured record explaining why a higher-priority route candidate was skipped.
public struct RouteRejection: Sendable, Codable, Equatable, Hashable {
    public let routeID: String
    public let reason: RouteRejectionReason
    public let detail: String

    public init(routeID: String, reason: RouteRejectionReason, detail: String) {
        self.routeID = routeID
        self.reason = reason
        self.detail = detail
    }
}

/// Self-healing structured errors surfaced by `JetsamGuard` with quantitative metrics and actionable remediation.
public enum JetsamGuardError: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    /// Process is in `.emergency` pressure or lacks minimum safe headroom for local inference.
    case memoryBudgetExhausted(
        pressureLevel: PressureLevel,
        availableHeadroomBytes: UInt64,
        minimumRequiredBytes: UInt64
    )

    /// Even after evicting all idle models, loading `modelID` would breach the residency budget.
    case insufficientHeadroomForModel(
        modelID: String,
        modelEstimatedBytes: UInt64,
        residentBytes: UInt64,
        budgetLimitBytes: UInt64,
        activeLockedBytes: UInt64
    )

    /// Device thermal state forbids admitting new local MLX workloads.
    case thermalThrottled(
        thermalLevel: ThermalLevel,
        modelID: String?
    )

    /// Maximum concurrent inference slots are occupied (often tightened by `.serious` thermal state).
    case concurrencyLimitReached(
        activeInferences: Int,
        limit: Int,
        thermalLevel: ThermalLevel
    )

    /// No candidate route satisfies memory, thermal, token-limit, offline, and privacy constraints.
    case noEligibleRoute(rejections: [RouteRejection])

    /// Machine-readable stable error code.
    public var code: String {
        switch self {
        case .memoryBudgetExhausted:
            return "JG_MEMORY_BUDGET_EXHAUSTED"
        case .insufficientHeadroomForModel:
            return "JG_INSUFFICIENT_HEADROOM_FOR_MODEL"
        case .thermalThrottled:
            return "JG_THERMAL_THROTTLED"
        case .concurrencyLimitReached:
            return "JG_CONCURRENCY_LIMIT_REACHED"
        case .noEligibleRoute:
            return "JG_NO_ELIGIBLE_ROUTE"
        }
    }

    /// Quantitative measured memory value associated with the error, if applicable.
    public var measuredBytes: UInt64? {
        switch self {
        case let .memoryBudgetExhausted(_, available, _):
            return available
        case let .insufficientHeadroomForModel(_, estimated, resident, _, _):
            return resident &+ estimated
        case .thermalThrottled, .concurrencyLimitReached, .noEligibleRoute:
            return nil
        }
    }

    /// Quantitative memory limit or requirement associated with the error, if applicable.
    public var limitBytes: UInt64? {
        switch self {
        case let .memoryBudgetExhausted(_, _, required):
            return required
        case let .insufficientHeadroomForModel(_, _, _, budgetLimit, _):
            return budgetLimit
        case .thermalThrottled, .concurrencyLimitReached, .noEligibleRoute:
            return nil
        }
    }

    /// Concrete, agent-readable remediation guidance.
    public var remediation: String {
        switch self {
        case let .memoryBudgetExhausted(level, available, required):
            return "Memory pressure is \(level.description) with \(Self.formatBytes(available)) headroom available (minimum required: \(Self.formatBytes(required))). Clear GPU caches, switch to a smaller 4-bit quantized model, or route via FallbackAdvisor to a cloud/lightweight endpoint."
        case let .insufficientHeadroomForModel(modelID, estimated, _, budgetLimit, locked):
            return "Model '\(modelID)' requires \(Self.formatBytes(estimated)), exceeding the \(Self.formatBytes(budgetLimit)) residency budget (\(Self.formatBytes(locked)) locked by active leases). Wait for active inferences to finish, use a smaller quantized model, or escalate via FallbackAdvisor."
        case let .thermalThrottled(level, modelID):
            let target = modelID.map { " for '\($0)'" } ?? ""
            return "Device thermal state is \(level.description), blocking new local MLX inference\(target). Wait for thermal recovery or route via FallbackAdvisor to a lightweight/remote candidate."
        case let .concurrencyLimitReached(active, limit, level):
            return "Active local inferences (\(active)) reached the current concurrency limit (\(limit)) under \(level.description) thermal state. Queue the request or wait for an existing lease to complete."
        case let .noEligibleRoute(rejections):
            let summary = rejections.map { "\($0.routeID): \($0.reason.rawValue)" }.joined(separator: ", ")
            return "All candidate routes were rejected [\(summary)]. Reduce prompt length, free memory by unloading idle models, or relax offline/privacy constraints if permitted."
        }
    }

    public var errorDescription: String? {
        description
    }

    public var description: String {
        "[\(code)] \(remediation)"
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gib >= 1.0 {
            return String(format: "%.2f GiB", gib)
        }
        let mib = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MiB", mib)
    }
}
