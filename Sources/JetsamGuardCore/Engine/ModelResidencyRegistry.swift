import Foundation

/// Tracks resident on-device models, active inference leases, deferred evictions, and LRU ordering.
///
/// Enforces two critical survivability invariants:
/// 1. Combined resident model footprint never silently accumulates past `maxResidentModelBytes`.
/// 2. Any model with `activeLeaseCount > 0` is NEVER forcibly unloaded mid-inference; instead it is
///    flagged `pendingEviction = true` and unloaded immediately when its final lease releases.
public struct ModelResidencyRegistry: Sendable {
    public struct Entry: Sendable {
        public let handle: any ManagedModelHandle
        public let modelID: String
        public let estimatedBytes: UInt64
        public var measuredBytes: UInt64?
        public var activeLeaseCount: Int
        public var pendingEviction: Bool
        public var lastAccessedAt: Date
        public var accessSequence: UInt64

        /// Active footprint accounted for in residency budget (prefers measured bytes over initial estimate).
        public var effectiveBytes: UInt64 { measuredBytes ?? estimatedBytes }
        public var isIdle: Bool { activeLeaseCount == 0 }
    }

    public enum LeaseReleaseResult: Sendable {
        case stillActive(remainingLeases: Int)
        case becameIdle
        case evictNow(handle: any ManagedModelHandle, freedBytes: UInt64, reason: String)
        case notFound
    }

    private var entries: [String: Entry] = [:]
    private var nextAccessSequence: UInt64 = 1

    public init() {}

    /// Total effective bytes (measured when calibrated, otherwise estimated) of all currently resident models.
    public var totalResidentBytes: UInt64 {
        entries.values.reduce(0) { $0 &+ $1.effectiveBytes }
    }

    /// Total effective bytes locked by models with at least one active lease.
    public var activeLockedBytes: UInt64 {
        entries.values.reduce(0) { partial, entry in
            entry.activeLeaseCount > 0 ? (partial &+ entry.effectiveBytes) : partial
        }
    }

    /// Number of currently resident models.
    public var count: Int {
        entries.count
    }

    /// Sorted list of resident model IDs (by LRU access sequence).
    public var residentModelIDs: [String] {
        entries.values
            .sorted { $0.accessSequence < $1.accessSequence }
            .map(\.modelID)
    }

    public func contains(modelID: String) -> Bool {
        entries[modelID] != nil
    }

    public func activeLeaseCount(for modelID: String) -> Int {
        entries[modelID]?.activeLeaseCount ?? 0
    }

    public func isPendingEviction(modelID: String) -> Bool {
        entries[modelID]?.pendingEviction ?? false
    }

    /// Returns the effective footprint currently accounted for `modelID`, or `nil` if not resident.
    public func effectiveFootprintBytes(for modelID: String) -> UInt64? {
        entries[modelID]?.effectiveBytes
    }

    /// Reconciles a resident model's accounted footprint using a real runtime measurement.
    @discardableResult
    public mutating func updateMeasuredBytes(
        for modelID: String,
        bytes: UInt64
    ) -> (previousBytes: UInt64, newBytes: UInt64)? {
        guard var entry = entries[modelID] else { return nil }
        let previous = entry.effectiveBytes
        entry.measuredBytes = bytes
        entries[modelID] = entry
        return (previous, bytes)
    }

    /// Registers a model as resident (or refreshes its LRU position if already resident).
    @discardableResult
    public mutating func register(_ handle: any ManagedModelHandle, at now: Date) -> Bool {
        let seq = bumpSequence()
        if var existing = entries[handle.modelID] {
            existing.lastAccessedAt = now
            existing.accessSequence = seq
            entries[handle.modelID] = existing
            return false
        }
        entries[handle.modelID] = Entry(
            handle: handle,
            modelID: handle.modelID,
            estimatedBytes: handle.estimatedMemoryBytes,
            measuredBytes: nil,
            activeLeaseCount: 0,
            pendingEviction: false,
            lastAccessedAt: now,
            accessSequence: seq
        )
        return true
    }

    /// Acquires a lease for `handle`, registering it if not yet present.
    public mutating func acquireLease(for handle: any ManagedModelHandle, at now: Date) -> (wasNewlyRegistered: Bool, leaseCount: Int) {
        let seq = bumpSequence()
        if var existing = entries[handle.modelID] {
            existing.activeLeaseCount += 1
            existing.lastAccessedAt = now
            existing.accessSequence = seq
            entries[handle.modelID] = existing
            return (false, existing.activeLeaseCount)
        } else {
            let entry = Entry(
                handle: handle,
                modelID: handle.modelID,
                estimatedBytes: handle.estimatedMemoryBytes,
                measuredBytes: nil,
                activeLeaseCount: 1,
                pendingEviction: false,
                lastAccessedAt: now,
                accessSequence: seq
            )
            entries[handle.modelID] = entry
            return (true, 1)
        }
    }

    /// Releases a single lease for `modelID`.
    /// If `activeLeaseCount` reaches 0 and `pendingEviction` is set, removes the entry immediately
    /// and returns `.evictNow` so the caller performs `await handle.unload()` outside the lock.
    public mutating func releaseLease(for modelID: String, at now: Date) -> LeaseReleaseResult {
        guard var entry = entries[modelID] else {
            return .notFound
        }
        if entry.activeLeaseCount > 0 {
            entry.activeLeaseCount -= 1
        }
        entry.lastAccessedAt = now

        if entry.activeLeaseCount > 0 {
            entries[modelID] = entry
            return .stillActive(remainingLeases: entry.activeLeaseCount)
        }

        if entry.pendingEviction {
            entries.removeValue(forKey: modelID)
            return .evictNow(
                handle: entry.handle,
                freedBytes: entry.effectiveBytes,
                reason: "deferred_eviction_on_lease_release"
            )
        }

        entries[modelID] = entry
        return .becameIdle
    }

    /// Removes and returns a specific idle model if resident and not currently leased.
    public mutating func removeIdleModel(modelID: String) -> Entry? {
        guard let entry = entries[modelID], entry.isIdle else { return nil }
        return entries.removeValue(forKey: modelID)
    }

    /// Removes and returns the oldest idle model (LRU) if one exists.
    public mutating func removeOldestIdleModel(excluding excludedModelID: String? = nil) -> Entry? {
        let candidate = entries.values
            .filter { $0.isIdle && $0.modelID != excludedModelID }
            .min { $0.accessSequence < $1.accessSequence }

        guard let candidate else { return nil }
        return entries.removeValue(forKey: candidate.modelID)
    }

    /// Removes and returns idle models in LRU order until at least `bytesToFree` have been reclaimed.
    public mutating func removeIdleModelsLRU(
        toFreeAtLeast bytesToFree: UInt64,
        excluding excludedModelID: String? = nil
    ) -> [Entry] {
        guard bytesToFree > 0 else { return [] }
        let idleSorted = entries.values
            .filter { $0.isIdle && $0.modelID != excludedModelID }
            .sorted { $0.accessSequence < $1.accessSequence }

        var evicted: [Entry] = []
        var freed: UInt64 = 0
        for entry in idleSorted {
            if let removed = entries.removeValue(forKey: entry.modelID) {
                evicted.append(removed)
                freed &+= removed.effectiveBytes
                if freed >= bytesToFree {
                    break
                }
            }
        }
        return evicted
    }

    /// Removes all idle models immediately and optionally marks active models as `pendingEviction`.
    public mutating func evictAllIdleModels(
        markActivePendingEviction: Bool
    ) -> (evicted: [Entry], deferredActive: [Entry]) {
        let sorted = entries.values.sorted { $0.accessSequence < $1.accessSequence }
        var evicted: [Entry] = []
        var deferred: [Entry] = []

        for var entry in sorted {
            if entry.isIdle {
                if let removed = entries.removeValue(forKey: entry.modelID) {
                    evicted.append(removed)
                }
            } else if markActivePendingEviction {
                if !entry.pendingEviction {
                    entry.pendingEviction = true
                    entries[entry.modelID] = entry
                }
                deferred.append(entry)
            }
        }

        return (evicted, deferred)
    }

    /// Removes and returns idle models that have been unused for at least `idleInterval`.
    public mutating func removeIdleModelsExceeding(
        idleInterval: TimeInterval,
        at now: Date
    ) -> [(entry: Entry, idleDuration: TimeInterval)] {
        let sorted = entries.values
            .filter { $0.isIdle }
            .sorted { $0.accessSequence < $1.accessSequence }

        var expired: [(Entry, TimeInterval)] = []
        for entry in sorted {
            let idleDuration = now.timeIntervalSince(entry.lastAccessedAt)
            if idleDuration >= idleInterval {
                if let removed = entries.removeValue(forKey: entry.modelID) {
                    expired.append((removed, idleDuration))
                }
            }
        }
        return expired
    }

    private mutating func bumpSequence() -> UInt64 {
        let current = nextAccessSequence
        nextAccessSequence &+= 1
        return current
    }
}
