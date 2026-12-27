import Foundation
import JetsamGuardCore

/// Deterministic telemetry simulator for injecting memory, Jetsam, thermal, and lifecycle signals in tests.
public actor SimulatedTelemetryProvider: SystemTelemetryProvider {
    private var snapshot: SystemTelemetrySnapshot
    private var continuations: [UUID: AsyncStream<TelemetryEvent>.Continuation] = [:]

    public init(initialSnapshot: SystemTelemetrySnapshot) {
        self.snapshot = initialSnapshot
    }

    public func currentSnapshot() async -> SystemTelemetrySnapshot {
        snapshot
    }

    public nonisolated func eventStream() -> AsyncStream<TelemetryEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            Task {
                await self.register(id: id, continuation: continuation)
            }
            continuation.onTermination = { @Sendable _ in
                Task {
                    await self.unregister(id: id)
                }
            }
        }
    }

    private func register(id: UUID, continuation: AsyncStream<TelemetryEvent>.Continuation) {
        continuations[id] = continuation
    }

    private func unregister(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    /// Updates the current snapshot and emits a `.snapshot` event.
    public func pushSnapshot(_ newSnapshot: SystemTelemetrySnapshot) {
        snapshot = newSnapshot
        broadcast(.snapshot(newSnapshot))
    }

    /// Updates headroom bytes while keeping other fields intact and emits `.snapshot`.
    public func setHeadroom(
        bytes: UInt64,
        osPressure: OSMemoryPressureSignal? = nil,
        at timestamp: Date = Date()
    ) {
        let updated = SystemTelemetrySnapshot(
            timestamp: timestamp,
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            availableHeadroomBytes: bytes,
            memoryFootprintBytes: snapshot.physicalMemoryBytes >= bytes ? snapshot.physicalMemoryBytes - bytes : 0,
            osPressureSignal: osPressure ?? snapshot.osPressureSignal,
            thermalLevel: snapshot.thermalLevel,
            isInBackground: snapshot.isInBackground
        )
        pushSnapshot(updated)
    }

    public func emitMemoryWarning(at timestamp: Date = Date()) {
        snapshot = SystemTelemetrySnapshot(
            timestamp: timestamp,
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            availableHeadroomBytes: snapshot.availableHeadroomBytes,
            memoryFootprintBytes: snapshot.memoryFootprintBytes,
            processMemoryLimitBytes: snapshot.processMemoryLimitBytes,
            osPressureSignal: .critical,
            thermalLevel: snapshot.thermalLevel,
            isInBackground: snapshot.isInBackground
        )
        broadcast(.memoryWarning(timestamp: timestamp))
    }

    public func emitMemoryPressure(_ signal: OSMemoryPressureSignal, at timestamp: Date = Date()) {
        broadcast(.memoryPressure(signal, timestamp: timestamp))
    }

    public func emitThermalState(_ level: ThermalLevel, at timestamp: Date = Date()) {
        snapshot = SystemTelemetrySnapshot(
            timestamp: timestamp,
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            availableHeadroomBytes: snapshot.availableHeadroomBytes,
            memoryFootprintBytes: snapshot.memoryFootprintBytes,
            osPressureSignal: snapshot.osPressureSignal,
            thermalLevel: level,
            isInBackground: snapshot.isInBackground
        )
        broadcast(.thermalStateChanged(level, timestamp: timestamp))
    }

    public func emitDidEnterBackground(at timestamp: Date = Date()) {
        snapshot = SystemTelemetrySnapshot(
            timestamp: timestamp,
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            availableHeadroomBytes: snapshot.availableHeadroomBytes,
            memoryFootprintBytes: snapshot.memoryFootprintBytes,
            osPressureSignal: snapshot.osPressureSignal,
            thermalLevel: snapshot.thermalLevel,
            isInBackground: true
        )
        broadcast(.didEnterBackground(timestamp: timestamp))
    }

    public func emitWillEnterForeground(at timestamp: Date = Date()) {
        snapshot = SystemTelemetrySnapshot(
            timestamp: timestamp,
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            availableHeadroomBytes: snapshot.availableHeadroomBytes,
            memoryFootprintBytes: snapshot.memoryFootprintBytes,
            osPressureSignal: snapshot.osPressureSignal,
            thermalLevel: snapshot.thermalLevel,
            isInBackground: false
        )
        broadcast(.willEnterForeground(timestamp: timestamp))
    }

    public func finishStreams() {
        for continuation in continuations.values {
            continuation.finish()
        }
        continuations.removeAll()
    }

    private func broadcast(_ event: TelemetryEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }
}
