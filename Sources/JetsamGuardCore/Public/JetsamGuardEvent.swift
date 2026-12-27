import Foundation

/// Structured telemetry event emitted by `ResourceWatchdog` over its `AsyncStream`.
public struct JetsamGuardEvent: Sendable, Codable, Equatable {
    public enum Kind: Sendable, Codable, Equatable {
        case pressureChanged(
            from: PressureLevel,
            to: PressureLevel,
            availableHeadroomBytes: UInt64,
            headroomRatio: Double
        )
        case cacheLimitAdjusted(
            previousBytes: UInt64,
            newBytes: UInt64,
            reason: String
        )
        case cacheCleared(
            reason: String,
            previousCacheBytes: UInt64
        )
        case modelRegistered(
            modelID: String,
            estimatedBytes: UInt64,
            totalResidentBytes: UInt64
        )
        case modelFootprintReconciled(
            modelID: String,
            previousBytes: UInt64,
            measuredBytes: UInt64,
            totalResidentBytes: UInt64
        )
        case modelEvicted(
            modelID: String,
            freedBytes: UInt64,
            reason: String
        )
        case modelEvictionDeferred(
            modelID: String,
            activeLeaseCount: Int,
            reason: String
        )
        case leaseStopRequested(
            modelID: String,
            leaseID: UUID,
            reason: LeaseStopReason
        )
        case admissionRejected(
            modelID: String,
            errorCode: String,
            remediation: String
        )
        case thermalThrottlingEngaged(
            level: ThermalLevel,
            maxConcurrentInferences: Int,
            kvRecommendation: KVCacheRecommendation
        )
        case thermalRecovered(level: ThermalLevel)
        case backgroundCleanupExecuted(
            evictedModelIDs: [String],
            cacheCleared: Bool
        )
        case idleModelUnloaded(
            modelID: String,
            idleDurationSeconds: TimeInterval
        )
        case routeRecommended(
            selectedRouteID: String,
            rejectedCount: Int,
            kvRecommendation: KVCacheRecommendation
        )
        case fallbackTriggered(
            reason: String,
            targetRouteID: String?
        )
    }

    public let timestamp: Date
    public let kind: Kind

    public init(timestamp: Date = Date(), kind: Kind) {
        self.timestamp = timestamp
        self.kind = kind
    }
}
