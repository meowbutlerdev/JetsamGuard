import Foundation

/// Extensible open-enum reason a cooperative early-stop signal was triggered for an active inference lease.
///
/// Implemented as a `RawRepresentable` struct so new stop reasons can be added in minor (`1.x`)
/// releases without breaking downstream callers.
public struct LeaseStopReason: RawRepresentable, Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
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

    /// Memory pressure escalated to `.emergency`; stopping generation early preserves partial output
    /// and allows immediate model eviction before iOS Jetsam terminates the process.
    public static let memoryEmergency = Self(rawValue: "memory_emergency")

    /// Device thermal state escalated to `.critical` while local MLX rejection is enabled.
    public static let thermalCritical = Self(rawValue: "thermal_critical")
}

/// Thread-safe cooperative cancellation context passed to `withModelLease` operations.
///
/// Designed for tight token-generation loops: reading `shouldStopGenerating` is synchronous and
/// lock-protected (no actor hop required per token), while `stopSignal` and `onStop(_:)` support
/// structured concurrency and callback-driven cancellation.
public final class LeaseContext: @unchecked Sendable {
    public let leaseID: UUID
    public let modelID: String

    private let lock = NSLock()
    private var _stopReason: LeaseStopReason?
    private var continuations: [UUID: AsyncStream<LeaseStopReason>.Continuation] = [:]
    private var callbacks: [@Sendable (LeaseStopReason) -> Void] = []
    private var isFinished: Bool = false

    internal init(leaseID: UUID, modelID: String) {
        self.leaseID = leaseID
        self.modelID = modelID
    }

    /// Synchronous, thread-safe flag checked inside token-generation loops to stop gracefully
    /// before Jetsam terminates the process.
    public var shouldStopGenerating: Bool {
        lock.withLock { _stopReason != nil }
    }

    /// Reason early stop was requested, or `nil` while execution may continue normally.
    public var stopReason: LeaseStopReason? {
        lock.withLock { _stopReason }
    }

    /// Async stream that emits once if an early-stop signal is triggered during this lease,
    /// then finishes cleanly when triggered or when the lease completes.
    public var stopSignal: AsyncStream<LeaseStopReason> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }

            let state: (reason: LeaseStopReason?, finished: Bool) = self.lock.withLock {
                if let existing = self._stopReason {
                    return (existing, true)
                }
                if self.isFinished {
                    return (nil, true)
                }
                self.continuations[id] = continuation
                return (nil, false)
            }

            if let reason = state.reason {
                continuation.yield(reason)
                continuation.finish()
                return
            }
            if state.finished {
                continuation.finish()
                return
            }

            continuation.onTermination = { @Sendable [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    /// Registers a callback invoked immediately if early stop is already active, or once when triggered.
    public func onStop(_ handler: @escaping @Sendable (LeaseStopReason) -> Void) {
        let existingReason: LeaseStopReason? = lock.withLock {
            if let existing = _stopReason {
                return existing
            }
            if !isFinished {
                callbacks.append(handler)
            }
            return nil
        }

        if let existingReason {
            handler(existingReason)
        }
    }

    /// Triggers cooperative early stop (idempotent — the first reason wins).
    /// Returns `true` if this call transitioned the context from running to stop-requested.
    @discardableResult
    internal func triggerStop(reason: LeaseStopReason) -> Bool {
        let toNotify: (continuations: [AsyncStream<LeaseStopReason>.Continuation], callbacks: [@Sendable (LeaseStopReason) -> Void])? =
            lock.withLock {
                guard _stopReason == nil, !isFinished else { return nil }
                _stopReason = reason
                let activeContinuations = Array(continuations.values)
                let activeCallbacks = callbacks
                continuations.removeAll()
                callbacks.removeAll()
                return (activeContinuations, activeCallbacks)
            }

        guard let toNotify else { return false }

        for continuation in toNotify.continuations {
            continuation.yield(reason)
            continuation.finish()
        }
        for callback in toNotify.callbacks {
            callback(reason)
        }
        return true
    }

    /// Closes all pending streams and releases callbacks when the lease ends.
    internal func finish() {
        let activeContinuations: [AsyncStream<LeaseStopReason>.Continuation] = lock.withLock {
            isFinished = true
            let list = Array(continuations.values)
            continuations.removeAll()
            callbacks.removeAll()
            return list
        }

        for continuation in activeContinuations {
            continuation.finish()
        }
    }
}
