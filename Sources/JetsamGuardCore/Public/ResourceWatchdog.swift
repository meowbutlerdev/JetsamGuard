import Foundation

/// Opaque token returned by `ResourceWatchdog.acquireLease` and consumed by `releaseLease`.
public struct ModelLeaseToken: Sendable, Hashable {
    public let leaseID: UUID
    public let modelID: String

    internal init(leaseID: UUID = UUID(), modelID: String) {
        self.leaseID = leaseID
        self.modelID = modelID
    }
}

/// Thread-safe event broadcaster backing `ResourceWatchdog.events` without actor-isolation friction.
private final class EventBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<JetsamGuardEvent>.Continuation] = [:]

    func makeStream() -> AsyncStream<JetsamGuardEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.lock.lock()
            self.continuations[id] = continuation
            self.lock.unlock()

            continuation.onTermination = { @Sendable _ in
                self.lock.lock()
                self.continuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    func emit(_ event: JetsamGuardEvent) {
        lock.lock()
        let activeContinuations = Array(continuations.values)
        lock.unlock()

        for continuation in activeContinuations {
            continuation.yield(event)
        }
    }

    func finishAll() {
        lock.lock()
        let activeContinuations = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()

        for continuation in activeContinuations {
            continuation.finish()
        }
    }
}

/// Atomic point-in-time snapshot of `ResourceWatchdog` runtime state captured in a single actor turn.
public struct WatchdogStateSnapshot: Sendable, Codable, Equatable {
    public let pressureLevel: PressureLevel
    public let thermalLevel: ThermalLevel
    public let isInBackground: Bool
    public let residentModelIDs: [String]
    public let totalResidentModelBytes: UInt64
    public let activeInferenceCount: Int
    public let lastTelemetrySnapshot: SystemTelemetrySnapshot?

    public init(
        pressureLevel: PressureLevel,
        thermalLevel: ThermalLevel,
        isInBackground: Bool,
        residentModelIDs: [String],
        totalResidentModelBytes: UInt64,
        activeInferenceCount: Int,
        lastTelemetrySnapshot: SystemTelemetrySnapshot?
    ) {
        self.pressureLevel = pressureLevel
        self.thermalLevel = thermalLevel
        self.isInBackground = isInBackground
        self.residentModelIDs = residentModelIDs
        self.totalResidentModelBytes = totalResidentModelBytes
        self.activeInferenceCount = max(0, activeInferenceCount)
        self.lastTelemetrySnapshot = lastTelemetrySnapshot
    }
}

/// Primary runtime survivability actor coordinating memory pressure defense, LRU model residency,
/// active lease protection, thermal throttling, lifecycle cleanup, and telemetry emission.
public actor ResourceWatchdog {
    public let policy: JetsamGuardPolicy
    private let memoryController: any MemoryController
    private let telemetry: any SystemTelemetryProvider
    private let broadcaster = EventBroadcaster()

    private var hysteresis: HysteresisController
    private var registry = ModelResidencyRegistry()
    private var _currentThermalLevel: ThermalLevel = .nominal
    private var _isInBackground: Bool = false
    private var _lastSnapshot: SystemTelemetrySnapshot?
    private var _activeInferenceCount: Int = 0
    private var lastAppliedCacheLimit: UInt64?
    private var activeLeaseContexts: [UUID: LeaseContext] = [:]

    private var monitoringTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var isMonitoring: Bool = false

    public init(
        policy: JetsamGuardPolicy,
        memoryController: any MemoryController,
        telemetry: any SystemTelemetryProvider
    ) {
        self.policy = policy
        self.memoryController = memoryController
        self.telemetry = telemetry
        self.hysteresis = HysteresisController(
            initialLevel: .nominal,
            recoveryCooldownSeconds: policy.recoveryCooldownSeconds
        )
    }

    deinit {
        monitoringTask?.cancel()
        pollingTask?.cancel()
        for context in activeLeaseContexts.values {
            context.finish()
        }
        broadcaster.finishAll()
    }

    /// Structured telemetry event stream for UI banners, logging, and metrics collection.
    public nonisolated var events: AsyncStream<JetsamGuardEvent> {
        broadcaster.makeStream()
    }

    // MARK: - Observable State

    public var currentPressureLevel: PressureLevel {
        hysteresis.currentLevel
    }

    public var currentThermalLevel: ThermalLevel {
        _currentThermalLevel
    }

    public var isInBackground: Bool {
        _isInBackground
    }

    public var lastSnapshot: SystemTelemetrySnapshot? {
        _lastSnapshot
    }

    public var currentKVCacheRecommendation: KVCacheRecommendation {
        BudgetCalculator.recommendedKVCache(
            pressureLevel: hysteresis.currentLevel,
            thermalLevel: _currentThermalLevel,
            policy: policy
        )
    }

    public var currentMaxConcurrentInferences: Int {
        BudgetCalculator.maxConcurrentInferences(
            thermalLevel: _currentThermalLevel,
            policy: policy
        )
    }

    public var totalResidentModelBytes: UInt64 {
        registry.totalResidentBytes
    }

    public var residentModelIDs: [String] {
        registry.residentModelIDs
    }

    public var activeInferenceCount: Int {
        _activeInferenceCount
    }

    public func activeLeaseCount(for modelID: String) -> Int {
        registry.activeLeaseCount(for: modelID)
    }

    public func isPendingEviction(modelID: String) -> Bool {
        registry.isPendingEviction(modelID: modelID)
    }

    /// Returns the effective memory footprint (measured if reconciled, otherwise estimated) for a resident model.
    public func residentFootprintBytes(for modelID: String) -> UInt64? {
        registry.effectiveFootprintBytes(for: modelID)
    }

    /// Captures all observable runtime state fields atomically within a single actor turn.
    public func runtimeStateSnapshot() -> WatchdogStateSnapshot {
        WatchdogStateSnapshot(
            pressureLevel: hysteresis.currentLevel,
            thermalLevel: _currentThermalLevel,
            isInBackground: _isInBackground,
            residentModelIDs: registry.residentModelIDs,
            totalResidentModelBytes: registry.totalResidentBytes,
            activeInferenceCount: _activeInferenceCount,
            lastTelemetrySnapshot: _lastSnapshot
        )
    }

    // MARK: - Monitoring Lifecycle

    /// Begins consuming telemetry events and periodic idle/headroom checks.
    public func startMonitoring() async {
        guard !isMonitoring else { return }
        isMonitoring = true

        let initial = await telemetry.currentSnapshot()
        await evaluateSnapshot(initial)

        let stream = telemetry.eventStream()
        monitoringTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                if Task.isCancelled { break }
                await self.handleTelemetryEvent(event)
            }
        }

        if policy.pollingIntervalSeconds > 0 {
            let intervalNanos = UInt64(policy.pollingIntervalSeconds * 1_000_000_000)
            pollingTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNanos)
                    guard let self, !Task.isCancelled else { break }
                    let snapshot = await self.telemetry.currentSnapshot()
                    await self.evaluateSnapshot(snapshot)
                    await self.sweepIdleModels(at: snapshot.timestamp)
                }
            }
        }
    }

    /// Stops active monitoring tasks.
    public func stopMonitoring() {
        isMonitoring = false
        monitoringTask?.cancel()
        monitoringTask = nil
        pollingTask?.cancel()
        pollingTask = nil
    }

    // MARK: - Telemetry & Pressure Handling

    private func handleTelemetryEvent(_ event: TelemetryEvent) async {
        switch event {
        case let .snapshot(snapshot):
            await evaluateSnapshot(snapshot)
        case let .memoryWarning(timestamp):
            await handleMemoryWarning(at: timestamp)
        case let .memoryPressure(signal, timestamp):
            let base: SystemTelemetrySnapshot
            if let existing = _lastSnapshot {
                base = existing
            } else {
                base = await telemetry.currentSnapshot()
            }
            let updated = SystemTelemetrySnapshot(
                timestamp: timestamp,
                physicalMemoryBytes: base.physicalMemoryBytes,
                availableHeadroomBytes: base.availableHeadroomBytes,
                memoryFootprintBytes: base.memoryFootprintBytes,
                processMemoryLimitBytes: base.processMemoryLimitBytes,
                osPressureSignal: signal,
                thermalLevel: _currentThermalLevel,
                isInBackground: _isInBackground
            )
            await evaluateSnapshot(updated)
        case let .thermalStateChanged(level, timestamp):
            await handleThermalStateChange(level, at: timestamp)
        case let .didEnterBackground(timestamp):
            await handleEnterBackground(at: timestamp)
        case let .willEnterForeground(timestamp):
            await handleEnterForeground(at: timestamp)
        }
    }

    /// Evaluates a telemetry snapshot synchronously through hysteresis and executes defensive actions.
    public func evaluateSnapshot(_ snapshot: SystemTelemetrySnapshot) async {
        _lastSnapshot = snapshot

        if snapshot.thermalLevel != _currentThermalLevel {
            await handleThermalStateChange(snapshot.thermalLevel, at: snapshot.timestamp)
        }

        if snapshot.isInBackground && !_isInBackground {
            await handleEnterBackground(at: snapshot.timestamp)
        } else if !snapshot.isInBackground && _isInBackground {
            await handleEnterForeground(at: snapshot.timestamp)
        }

        let rawLevel = BudgetCalculator.evaluateRawPressure(snapshot: snapshot, policy: policy)
        let transition = hysteresis.evaluate(rawLevel: rawLevel, at: snapshot.timestamp)

        if transition.didChange {
            emit(
                .pressureChanged(
                    from: transition.previous,
                    to: transition.current,
                    availableHeadroomBytes: snapshot.availableHeadroomBytes,
                    headroomRatio: snapshot.headroomRatio
                ),
                at: snapshot.timestamp
            )
            await applyPressureDefense(
                for: transition.current,
                reason: "pressure_transition_\(transition.previous.description)_to_\(transition.current.description)",
                at: snapshot.timestamp
            )
        } else if lastAppliedCacheLimit == nil {
            await applyCacheLimit(
                for: transition.current,
                reason: "initial_policy_baseline",
                at: snapshot.timestamp
            )
        }
    }

    /// Handles an OS memory warning (e.g., iOS `didReceiveMemoryWarning`), forcing at least `.critical`.
    public func handleMemoryWarning(at now: Date = Date()) async {
        let transition = hysteresis.forceAtLeast(.critical)
        let headroom = _lastSnapshot?.availableHeadroomBytes ?? 0
        let ratio = _lastSnapshot?.headroomRatio ?? 0

        if transition.didChange {
            emit(
                .pressureChanged(
                    from: transition.previous,
                    to: transition.current,
                    availableHeadroomBytes: headroom,
                    headroomRatio: ratio
                ),
                at: now
            )
        }

        await applyPressureDefense(
            for: hysteresis.currentLevel,
            reason: "os_memory_warning",
            at: now
        )
    }

    /// Updates thermal state and emits throttling/recovery events.
    public func handleThermalStateChange(_ level: ThermalLevel, at now: Date = Date()) async {
        let previous = _currentThermalLevel
        _currentThermalLevel = level
        guard level != previous else { return }

        if level >= .serious {
            emit(
                .thermalThrottlingEngaged(
                    level: level,
                    maxConcurrentInferences: currentMaxConcurrentInferences,
                    kvRecommendation: currentKVCacheRecommendation
                ),
                at: now
            )
            if level == .critical && policy.rejectLocalMLXOnThermalCritical {
                triggerActiveLeaseStops(reason: .thermalCritical, at: now)
                emit(
                    .fallbackTriggered(
                        reason: RouteRejectionReason.thermalCritical.rawValue,
                        targetRouteID: nil
                    ),
                    at: now
                )
            }
        } else if previous >= .serious {
            emit(.thermalRecovered(level: level), at: now)
        }
    }

    /// Executes background residency cleanup to prevent iOS background Jetsam termination.
    public func handleEnterBackground(at now: Date = Date()) async {
        _isInBackground = true
        var evictedIDs: [String] = []

        if policy.unloadIdleModelsOnBackground {
            let outcome = registry.evictAllIdleModels(markActivePendingEviction: false)
            for entry in outcome.evicted {
                evictedIDs.append(entry.modelID)
                await entry.handle.unload()
                emit(
                    .modelEvicted(
                        modelID: entry.modelID,
                        freedBytes: entry.effectiveBytes,
                        reason: "background_cleanup"
                    ),
                    at: now
                )
            }
        }

        var didClearCache = false
        if policy.clearCacheOnBackground {
            await clearCacheAndEmit(reason: "enter_background", at: now)
            didClearCache = true
        }

        emit(
            .backgroundCleanupExecuted(
                evictedModelIDs: evictedIDs,
                cacheCleared: didClearCache
            ),
            at: now
        )
    }

    /// Marks the app as foregrounded again.
    public func handleEnterForeground(at now: Date = Date()) async {
        _isInBackground = false
        _ = now
    }

    /// Unloads idle models whose last access exceeds `policy.idleUnloadIntervalSeconds`.
    @discardableResult
    public func sweepIdleModels(at now: Date = Date()) async -> [String] {
        guard policy.idleUnloadIntervalSeconds > 0 else { return [] }
        let expired = registry.removeIdleModelsExceeding(
            idleInterval: policy.idleUnloadIntervalSeconds,
            at: now
        )
        guard !expired.isEmpty else { return [] }

        var unloadedIDs: [String] = []
        for (entry, idleDuration) in expired {
            await entry.handle.unload()
            unloadedIDs.append(entry.modelID)
            emit(
                .idleModelUnloaded(
                    modelID: entry.modelID,
                    idleDurationSeconds: idleDuration
                ),
                at: now
            )
            emit(
                .modelEvicted(
                    modelID: entry.modelID,
                    freedBytes: entry.effectiveBytes,
                    reason: "idle_timeout"
                ),
                at: now
            )
        }

        await clearCacheAndEmit(reason: "idle_model_sweep", at: now)
        return unloadedIDs
    }

    // MARK: - Model Budget, Admission & Lease Protection

    /// Ensures residency budget is available for `requiredBytes`, evicting idle LRU models as needed.
    /// Throws structured `JetsamGuardError` before load if the budget or system state cannot admit it.
    public func ensureBudget(
        forBytes requiredBytes: UInt64,
        modelID: String = "anonymous_model",
        at now: Date = Date()
    ) async throws {
        // 1. Block local admission in `.emergency` pressure.
        if hysteresis.currentLevel == .emergency {
            let available = _lastSnapshot?.availableHeadroomBytes ?? 0
            let err = JetsamGuardError.memoryBudgetExhausted(
                pressureLevel: .emergency,
                availableHeadroomBytes: available,
                minimumRequiredBytes: max(requiredBytes, policy.emergencyAbsoluteHeadroomBytes)
            )
            emit(
                .admissionRejected(modelID: modelID, errorCode: err.code, remediation: err.remediation),
                at: now
            )
            throw err
        }

        // 2. Block local MLX admission on `.critical` thermal state when configured.
        if _currentThermalLevel == .critical && policy.rejectLocalMLXOnThermalCritical {
            let err = JetsamGuardError.thermalThrottled(thermalLevel: .critical, modelID: modelID)
            emit(
                .admissionRejected(modelID: modelID, errorCode: err.code, remediation: err.remediation),
                at: now
            )
            throw err
        }

        // 3. If model is already resident, no additional residency bytes are needed.
        if registry.contains(modelID: modelID) {
            return
        }

        // 4. Single model larger than total policy budget can never fit.
        if requiredBytes > policy.maxResidentModelBytes {
            let err = JetsamGuardError.insufficientHeadroomForModel(
                modelID: modelID,
                modelEstimatedBytes: requiredBytes,
                residentBytes: registry.totalResidentBytes,
                budgetLimitBytes: policy.maxResidentModelBytes,
                activeLockedBytes: registry.activeLockedBytes
            )
            emit(
                .admissionRejected(modelID: modelID, errorCode: err.code, remediation: err.remediation),
                at: now
            )
            throw err
        }

        // 5. Evict LRU idle models until `totalResidentBytes + requiredBytes <= maxResidentModelBytes`.
        while registry.totalResidentBytes &+ requiredBytes > policy.maxResidentModelBytes {
            let overflow = (registry.totalResidentBytes &+ requiredBytes) - policy.maxResidentModelBytes
            let evictedEntries = registry.removeIdleModelsLRU(
                toFreeAtLeast: overflow,
                excluding: modelID
            )

            if evictedEntries.isEmpty {
                let err = JetsamGuardError.insufficientHeadroomForModel(
                    modelID: modelID,
                    modelEstimatedBytes: requiredBytes,
                    residentBytes: registry.totalResidentBytes,
                    budgetLimitBytes: policy.maxResidentModelBytes,
                    activeLockedBytes: registry.activeLockedBytes
                )
                emit(
                    .admissionRejected(modelID: modelID, errorCode: err.code, remediation: err.remediation),
                    at: now
                )
                throw err
            }

            for entry in evictedEntries {
                await entry.handle.unload()
                emit(
                    .modelEvicted(
                        modelID: entry.modelID,
                        freedBytes: entry.effectiveBytes,
                        reason: "lru_residency_budget"
                    ),
                    at: now
                )
            }
            await clearCacheAndEmit(reason: "lru_eviction_reclaim", at: now)
        }
    }

    /// Reconciles a resident model's accounted footprint using a real runtime measurement.
    /// If the measured footprint exceeds the initial estimate and pushes total residency over
    /// `policy.maxResidentModelBytes`, idle LRU models are immediately evicted to restore budget compliance.
    public func updateMeasuredFootprint(
        for modelID: String,
        bytes: UInt64,
        at now: Date = Date()
    ) async {
        guard let update = registry.updateMeasuredBytes(for: modelID, bytes: bytes) else {
            return
        }
        emit(
            .modelFootprintReconciled(
                modelID: modelID,
                previousBytes: update.previousBytes,
                measuredBytes: update.newBytes,
                totalResidentBytes: registry.totalResidentBytes
            ),
            at: now
        )

        if registry.totalResidentBytes > policy.maxResidentModelBytes {
            let overflow = registry.totalResidentBytes - policy.maxResidentModelBytes
            let evicted = registry.removeIdleModelsLRU(toFreeAtLeast: overflow, excluding: modelID)
            if !evicted.isEmpty {
                for entry in evicted {
                    await entry.handle.unload()
                    emit(
                        .modelEvicted(
                            modelID: entry.modelID,
                            freedBytes: entry.effectiveBytes,
                            reason: "measured_footprint_reconcile_trim"
                        ),
                        at: now
                    )
                }
                await clearCacheAndEmit(reason: "measured_footprint_reconcile_reclaim", at: now)
            }
        }
    }

    /// Manually evicts a specific idle model and clears GPU cache.
    /// Returns `false` without unloading if the model is not resident or currently holds an active lease.
    @discardableResult
    public func evictModel(modelID: String, at now: Date = Date()) async -> Bool {
        guard let removed = registry.removeIdleModel(modelID: modelID) else {
            return false
        }
        await removed.handle.unload()
        emit(
            .modelEvicted(
                modelID: removed.modelID,
                freedBytes: removed.effectiveBytes,
                reason: "manual_eviction"
            ),
            at: now
        )
        await clearCacheAndEmit(reason: "manual_eviction_reclaim", at: now)
        return true
    }

    /// Manually evicts all currently idle models and clears GPU cache. Active leases remain protected.
    @discardableResult
    public func evictAllIdleModels(at now: Date = Date()) async -> [String] {
        let outcome = registry.evictAllIdleModels(markActivePendingEviction: false)
        guard !outcome.evicted.isEmpty else { return [] }

        var evictedIDs: [String] = []
        for entry in outcome.evicted {
            evictedIDs.append(entry.modelID)
            await entry.handle.unload()
            emit(
                .modelEvicted(
                    modelID: entry.modelID,
                    freedBytes: entry.effectiveBytes,
                    reason: "manual_evict_all_idle"
                ),
                at: now
            )
        }
        await clearCacheAndEmit(reason: "manual_evict_all_idle_reclaim", at: now)
        return evictedIDs
    }

    /// Acquires a protected inference lease for `handle`.
    /// Callers should prefer `withModelLease(_:operation:)` so release is guaranteed.
    public func acquireLease(
        for handle: any ManagedModelHandle,
        at now: Date = Date()
    ) async throws -> ModelLeaseToken {
        let acquired = try await acquireLeaseInternal(for: handle, at: now)
        return acquired.token
    }

    private func acquireLeaseInternal(
        for handle: any ManagedModelHandle,
        at now: Date
    ) async throws -> (token: ModelLeaseToken, context: LeaseContext, wasNewlyRegistered: Bool) {
        // Check concurrency limit first.
        let concurrencyLimit = currentMaxConcurrentInferences
        if concurrencyLimit == 0 && _currentThermalLevel == .critical && policy.rejectLocalMLXOnThermalCritical {
            let err = JetsamGuardError.thermalThrottled(thermalLevel: .critical, modelID: handle.modelID)
            emit(.admissionRejected(modelID: handle.modelID, errorCode: err.code, remediation: err.remediation), at: now)
            throw err
        }
        if _activeInferenceCount >= concurrencyLimit {
            let err = JetsamGuardError.concurrencyLimitReached(
                activeInferences: _activeInferenceCount,
                limit: concurrencyLimit,
                thermalLevel: _currentThermalLevel
            )
            emit(.admissionRejected(modelID: handle.modelID, errorCode: err.code, remediation: err.remediation), at: now)
            throw err
        }

        try await ensureBudget(
            forBytes: handle.estimatedMemoryBytes,
            modelID: handle.modelID,
            at: now
        )

        // Re-check post-suspension invariants (actor reentrancy safety under concurrent tasks).
        if hysteresis.currentLevel == .emergency {
            let available = _lastSnapshot?.availableHeadroomBytes ?? 0
            let err = JetsamGuardError.memoryBudgetExhausted(
                pressureLevel: .emergency,
                availableHeadroomBytes: available,
                minimumRequiredBytes: max(handle.estimatedMemoryBytes, policy.emergencyAbsoluteHeadroomBytes)
            )
            emit(.admissionRejected(modelID: handle.modelID, errorCode: err.code, remediation: err.remediation), at: now)
            throw err
        }
        if _activeInferenceCount >= currentMaxConcurrentInferences {
            let err = JetsamGuardError.concurrencyLimitReached(
                activeInferences: _activeInferenceCount,
                limit: currentMaxConcurrentInferences,
                thermalLevel: _currentThermalLevel
            )
            emit(.admissionRejected(modelID: handle.modelID, errorCode: err.code, remediation: err.remediation), at: now)
            throw err
        }
        if !registry.contains(modelID: handle.modelID)
            && (registry.totalResidentBytes &+ handle.estimatedMemoryBytes > policy.maxResidentModelBytes)
        {
            let err = JetsamGuardError.insufficientHeadroomForModel(
                modelID: handle.modelID,
                modelEstimatedBytes: handle.estimatedMemoryBytes,
                residentBytes: registry.totalResidentBytes,
                budgetLimitBytes: policy.maxResidentModelBytes,
                activeLockedBytes: registry.activeLockedBytes
            )
            emit(.admissionRejected(modelID: handle.modelID, errorCode: err.code, remediation: err.remediation), at: now)
            throw err
        }

        let (wasNewlyRegistered, _) = registry.acquireLease(for: handle, at: now)
        _activeInferenceCount += 1

        if wasNewlyRegistered {
            emit(
                .modelRegistered(
                    modelID: handle.modelID,
                    estimatedBytes: handle.estimatedMemoryBytes,
                    totalResidentBytes: registry.totalResidentBytes
                ),
                at: now
            )
        }

        let token = ModelLeaseToken(modelID: handle.modelID)
        let context = LeaseContext(leaseID: token.leaseID, modelID: handle.modelID)
        activeLeaseContexts[token.leaseID] = context
        return (token, context, wasNewlyRegistered)
    }

    /// Releases a previously acquired lease. Calling `releaseLease` more than once for the same
    /// token is a safe no-op. If the model was marked `pendingEviction` while in use and this was
    /// its final active lease, immediately unloads the model and clears GPU cache.
    public func releaseLease(_ token: ModelLeaseToken, at now: Date = Date()) async {
        guard let context = activeLeaseContexts.removeValue(forKey: token.leaseID) else {
            return
        }
        context.finish()
        if _activeInferenceCount > 0 {
            _activeInferenceCount -= 1
        }

        let outcome = registry.releaseLease(for: token.modelID, at: now)
        switch outcome {
        case .stillActive, .becameIdle, .notFound:
            break
        case let .evictNow(handle, freedBytes, reason):
            await handle.unload()
            emit(
                .modelEvicted(
                    modelID: handle.modelID,
                    freedBytes: freedBytes,
                    reason: reason
                ),
                at: now
            )
            await clearCacheAndEmit(reason: "deferred_eviction_reclaim", at: now)
        }
    }

    /// Removes an idle phantom registration when an initial model load fails before allocating memory.
    private func dropPhantomRegistration(modelID: String) {
        _ = registry.removeIdleModel(modelID: modelID)
    }

    /// Wraps an inference operation in a protected model lease.
    /// Guarantees lease release and deferred eviction execution even if `operation` throws.
    public func withModelLease<T: Sendable>(
        _ handle: any ManagedModelHandle,
        at now: Date? = nil,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async throws -> T {
        try await withModelLease(handle, at: now, isolation: isolation) { _ in
            try await operation()
        }
    }

    /// Wraps an inference operation in a protected model lease with a cooperative early-stop `LeaseContext`.
    /// Check `context.shouldStopGenerating` in token-generation loops to stop gracefully on `.emergency`
    /// pressure (or `.critical` thermals), preserve partial output, and trigger immediate post-lease eviction.
    public func withModelLease<T: Sendable>(
        _ handle: any ManagedModelHandle,
        at now: Date? = nil,
        isolation: isolated (any Actor)? = #isolation,
        operation: (LeaseContext) async throws -> T
    ) async throws -> T {
        let acquireTime = now ?? Date()
        let (token, context, wasNewlyRegistered) = try await acquireLeaseInternal(for: handle, at: acquireTime)
        let currentActive = await activeInferenceCount
        let shouldMeasure = policy.reconcileMeasuredFootprint
            && wasNewlyRegistered
            && currentActive == 1
        let activeBefore: UInt64 = shouldMeasure ? await memoryController.currentActiveMemoryBytes() : 0

        do {
            let result = try await operation(context)
            let finishTime = now ?? Date()
            if shouldMeasure {
                let activeAfter = await memoryController.currentActiveMemoryBytes()
                if activeAfter > activeBefore {
                    await updateMeasuredFootprint(
                        for: handle.modelID,
                        bytes: activeAfter - activeBefore,
                        at: finishTime
                    )
                }
            }
            await releaseLease(token, at: finishTime)
            return result
        } catch {
            let isSoleLease = (await activeLeaseCount(for: handle.modelID)) == 1
            let inUse = await handle.isInUse
            let activeAfter: UInt64 = shouldMeasure ? await memoryController.currentActiveMemoryBytes() : activeBefore
            await releaseLease(token, at: now ?? Date())
            if wasNewlyRegistered && isSoleLease && !inUse && activeAfter <= activeBefore {
                await dropPhantomRegistration(modelID: handle.modelID)
            }
            throw error
        }
    }

    /// Evaluates candidate routes against live memory pressure, thermal state, headroom, and privacy constraints.
    public func recommendRoute(
        for request: InferenceRequestDescriptor,
        candidates: [InferenceRoute],
        at now: Date = Date()
    ) throws -> RouteDecision {
        let advisor = FallbackAdvisor(policy: policy)
        let headroom = _lastSnapshot?.availableHeadroomBytes ?? policy.maxResidentModelBytes
        let decision = try advisor.recommendRoute(
            for: request,
            candidates: candidates,
            pressureLevel: hysteresis.currentLevel,
            thermalLevel: _currentThermalLevel,
            availableHeadroomBytes: headroom,
            residentModelIDs: Set(registry.residentModelIDs)
        )

        emit(
            .routeRecommended(
                selectedRouteID: decision.selectedRoute.routeID,
                rejectedCount: decision.rejections.count,
                kvRecommendation: decision.kvCacheRecommendation
            ),
            at: now
        )

        if let firstRejection = decision.rejections.first {
            emit(
                .fallbackTriggered(
                    reason: firstRejection.reason.rawValue,
                    targetRouteID: decision.selectedRoute.routeID
                ),
                at: now
            )
        }

        return decision
    }

    // MARK: - Internal Defense Helpers

    private func applyPressureDefense(
        for level: PressureLevel,
        reason: String,
        at now: Date
    ) async {
        await applyCacheLimit(for: level, reason: reason, at: now)

        switch level {
        case .nominal:
            break

        case .elevated:
            // Evict the single oldest idle model and clear GPU cache so freed MLXArray buffers
            // moved from activeMemory into cacheMemory are reclaimed immediately.
            if let oldest = registry.removeOldestIdleModel() {
                await oldest.handle.unload()
                emit(
                    .modelEvicted(
                        modelID: oldest.modelID,
                        freedBytes: oldest.effectiveBytes,
                        reason: "elevated_pressure_lru_eviction"
                    ),
                    at: now
                )
                await clearCacheAndEmit(reason: "elevated_eviction_reclaim", at: now)
            }

        case .critical:
            // Evict all idle models BEFORE clearing GPU cache so freed MLXArray buffers
            // moved into MLX.Memory.cacheMemory on unload() are immediately reclaimed.
            let outcome = registry.evictAllIdleModels(markActivePendingEviction: true)
            for entry in outcome.evicted {
                await entry.handle.unload()
                emit(
                    .modelEvicted(
                        modelID: entry.modelID,
                        freedBytes: entry.effectiveBytes,
                        reason: "critical_pressure_eviction"
                    ),
                    at: now
                )
            }
            for active in outcome.deferredActive {
                emit(
                    .modelEvictionDeferred(
                        modelID: active.modelID,
                        activeLeaseCount: active.activeLeaseCount,
                        reason: "critical_pressure_active_lease_protected"
                    ),
                    at: now
                )
            }
            await clearCacheAndEmit(reason: "critical_pressure", at: now)

        case .emergency:
            // Zero cache limit (already applied above), signal active leases to stop early,
            // evict all idle models first, then clear cache so freed MLXArray buffers are returned
            // to the OS immediately, and emit fallback signal.
            triggerActiveLeaseStops(reason: .memoryEmergency, at: now)
            let outcome = registry.evictAllIdleModels(markActivePendingEviction: true)
            for entry in outcome.evicted {
                await entry.handle.unload()
                emit(
                    .modelEvicted(
                        modelID: entry.modelID,
                        freedBytes: entry.effectiveBytes,
                        reason: "emergency_pressure_eviction"
                    ),
                    at: now
                )
            }
            for active in outcome.deferredActive {
                emit(
                    .modelEvictionDeferred(
                        modelID: active.modelID,
                        activeLeaseCount: active.activeLeaseCount,
                        reason: "emergency_pressure_active_lease_protected"
                    ),
                    at: now
                )
            }
            await clearCacheAndEmit(reason: "emergency_pressure", at: now)
            emit(
                .fallbackTriggered(
                    reason: RouteRejectionReason.memoryEmergency.rawValue,
                    targetRouteID: nil
                ),
                at: now
            )
        }
    }

    private func triggerActiveLeaseStops(reason: LeaseStopReason, at now: Date) {
        for context in activeLeaseContexts.values {
            if context.triggerStop(reason: reason) {
                emit(
                    .leaseStopRequested(
                        modelID: context.modelID,
                        leaseID: context.leaseID,
                        reason: reason
                    ),
                    at: now
                )
            }
        }
    }

    private func applyCacheLimit(
        for level: PressureLevel,
        reason: String,
        at now: Date
    ) async {
        let target = BudgetCalculator.targetCacheLimitBytes(for: level, policy: policy)
        let previous = await memoryController.currentCacheLimitBytes()
        if lastAppliedCacheLimit != target || previous != target {
            await memoryController.setCacheLimitBytes(target)
            lastAppliedCacheLimit = target
            emit(
                .cacheLimitAdjusted(
                    previousBytes: previous,
                    newBytes: target,
                    reason: reason
                ),
                at: now
            )
        }
    }

    private func clearCacheAndEmit(reason: String, at now: Date) async {
        let previousCache = await memoryController.currentCacheMemoryBytes()
        await memoryController.clearCache()
        emit(
            .cacheCleared(reason: reason, previousCacheBytes: previousCache),
            at: now
        )
    }

    private func emit(_ kind: JetsamGuardEvent.Kind, at timestamp: Date) {
        broadcaster.emit(JetsamGuardEvent(timestamp: timestamp, kind: kind))
    }
}
