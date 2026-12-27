import Foundation
import JetsamGuardCore

#if canImport(os)
import os
#endif

/// Lightweight `os.Logger` sink for `ResourceWatchdog.events`.
///
/// Connects live survivability transitions, model evictions, footprint reconciliations,
/// cache clears, and cooperative early-stop signals directly to Xcode Console and Instruments:
/// ```swift
/// let logTask = OSLogEventSink().attach(to: watchdog)
/// ```
public final class OSLogEventSink: Sendable {
    #if canImport(os)
    private let logger: Logger

    public init(
        subsystem: String = "com.jetsamguard",
        category: String = "Survivability"
    ) {
        self.logger = Logger(subsystem: subsystem, category: category)
    }

    public init(logger: Logger) {
        self.logger = logger
    }
    #else
    public init(
        subsystem: String = "com.jetsamguard",
        category: String = "Survivability"
    ) {}
    #endif

    /// Starts a background task forwarding every event from `watchdog.events` to `os.Logger`.
    /// Cancel the returned `Task` to detach the sink.
    @discardableResult
    public func attach(to watchdog: ResourceWatchdog) -> Task<Void, Never> {
        let stream = watchdog.events
        return Task { [self] in
            for await event in stream {
                if Task.isCancelled { break }
                self.log(event)
            }
        }
    }

    /// Logs a single `JetsamGuardEvent` at an appropriate severity level.
    public func log(_ event: JetsamGuardEvent) {
        let message = Self.formatMessage(for: event)
        #if canImport(os)
        switch event.kind {
        case let .pressureChanged(_, to, _, _):
            switch to {
            case .nominal:
                logger.info("\(message, privacy: .public)")
            case .elevated:
                logger.notice("\(message, privacy: .public)")
            case .critical:
                logger.error("\(message, privacy: .public)")
            case .emergency:
                logger.fault("\(message, privacy: .public)")
            }
        case .cacheLimitAdjusted,
             .cacheCleared,
             .modelRegistered,
             .modelFootprintReconciled,
             .thermalRecovered,
             .backgroundCleanupExecuted,
             .idleModelUnloaded,
             .routeRecommended:
            logger.info("\(message, privacy: .public)")
        case .modelEvicted, .modelEvictionDeferred, .fallbackTriggered:
            logger.notice("\(message, privacy: .public)")
        case .admissionRejected, .thermalThrottlingEngaged:
            logger.error("\(message, privacy: .public)")
        case .leaseStopRequested:
            logger.fault("\(message, privacy: .public)")
        }
        #else
        _ = message
        #endif
    }

    /// Deterministic single-line log representation of `event`.
    public static func formatMessage(for event: JetsamGuardEvent) -> String {
        switch event.kind {
        case let .pressureChanged(from, to, headroom, ratio):
            let pct = Int((ratio * 100.0).rounded())
            return "pressure \(from.description) -> \(to.description) (headroom=\(formatBytes(headroom)), \(pct)%)"
        case let .cacheLimitAdjusted(previous, new, reason):
            return "cacheLimit \(formatBytes(previous)) -> \(formatBytes(new)) reason=\(reason)"
        case let .cacheCleared(reason, previousCache):
            return "clearCache reclaimed=\(formatBytes(previousCache)) reason=\(reason)"
        case let .modelRegistered(modelID, estimated, total):
            return "modelRegistered id=\(modelID) est=\(formatBytes(estimated)) totalResident=\(formatBytes(total))"
        case let .modelFootprintReconciled(modelID, previous, measured, total):
            return "footprintReconciled id=\(modelID) \(formatBytes(previous)) -> \(formatBytes(measured)) totalResident=\(formatBytes(total))"
        case let .modelEvicted(modelID, freed, reason):
            return "modelEvicted id=\(modelID) freed=\(formatBytes(freed)) reason=\(reason)"
        case let .modelEvictionDeferred(modelID, leaseCount, reason):
            return "modelEvictionDeferred id=\(modelID) activeLeases=\(leaseCount) reason=\(reason)"
        case let .leaseStopRequested(modelID, leaseID, reason):
            return "leaseStopRequested id=\(modelID) lease=\(leaseID.uuidString) reason=\(reason.rawValue)"
        case let .admissionRejected(modelID, code, _):
            return "admissionRejected id=\(modelID) code=\(code)"
        case let .thermalThrottlingEngaged(level, maxConcurrent, kv):
            return "thermalThrottling level=\(level.description) maxConcurrent=\(maxConcurrent) kv=\(kv.description)"
        case let .thermalRecovered(level):
            return "thermalRecovered level=\(level.description)"
        case let .backgroundCleanupExecuted(evictedIDs, cacheCleared):
            return "backgroundCleanup evicted=\(evictedIDs.count) cacheCleared=\(cacheCleared)"
        case let .idleModelUnloaded(modelID, idleSeconds):
            return "idleModelUnloaded id=\(modelID) idle=\(String(format: "%.1fs", idleSeconds))"
        case let .routeRecommended(selectedRouteID, rejectedCount, kv):
            return "routeRecommended route=\(selectedRouteID) rejected=\(rejectedCount) kv=\(kv.description)"
        case let .fallbackTriggered(reason, targetRouteID):
            return "fallbackTriggered reason=\(reason) target=\(targetRouteID ?? "none")"
        }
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
