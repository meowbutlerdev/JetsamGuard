import Foundation

/// Point-in-time snapshot of system memory, Jetsam headroom, thermal state, and lifecycle state.
public struct SystemTelemetrySnapshot: Sendable, Codable, Equatable {
    public let timestamp: Date
    public let physicalMemoryBytes: UInt64
    public let availableHeadroomBytes: UInt64
    public let memoryFootprintBytes: UInt64
    /// Effective per-process memory ceiling (e.g., `os_proc_available_memory + phys_footprint` on iOS).
    /// When provided, `headroomRatio` is computed against this Jetsam ceiling rather than total physical RAM.
    public let processMemoryLimitBytes: UInt64?
    public let osPressureSignal: OSMemoryPressureSignal
    public let thermalLevel: ThermalLevel
    public let isInBackground: Bool

    public init(
        timestamp: Date = Date(),
        physicalMemoryBytes: UInt64,
        availableHeadroomBytes: UInt64,
        memoryFootprintBytes: UInt64 = 0,
        processMemoryLimitBytes: UInt64? = nil,
        osPressureSignal: OSMemoryPressureSignal = .normal,
        thermalLevel: ThermalLevel = .nominal,
        isInBackground: Bool = false
    ) {
        self.timestamp = timestamp
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableHeadroomBytes = availableHeadroomBytes
        self.memoryFootprintBytes = memoryFootprintBytes
        self.processMemoryLimitBytes = processMemoryLimitBytes
        self.osPressureSignal = osPressureSignal
        self.thermalLevel = thermalLevel
        self.isInBackground = isInBackground
    }

    /// Effective ceiling used as the denominator for `headroomRatio`.
    public var effectiveMemoryCeilingBytes: UInt64 {
        if let limit = processMemoryLimitBytes, limit > 0 {
            return limit
        }
        return physicalMemoryBytes
    }

    /// Fraction of available headroom relative to `effectiveMemoryCeilingBytes` (process Jetsam ceiling on iOS,
    /// or total physical memory when no per-process limit is reported). Clamped to `[0.0, 1.0]`.
    public var headroomRatio: Double {
        let ceiling = effectiveMemoryCeilingBytes
        guard ceiling > 0 else { return 0.0 }
        let ratio = Double(availableHeadroomBytes) / Double(ceiling)
        return min(max(ratio, 0.0), 1.0)
    }
}

/// Asynchronous OS/runtime telemetry events pushed to `ResourceWatchdog`.
public enum TelemetryEvent: Sendable, Equatable {
    case snapshot(SystemTelemetrySnapshot)
    case memoryWarning(timestamp: Date = Date())
    case memoryPressure(OSMemoryPressureSignal, timestamp: Date = Date())
    case thermalStateChanged(ThermalLevel, timestamp: Date = Date())
    case didEnterBackground(timestamp: Date = Date())
    case willEnterForeground(timestamp: Date = Date())
}

/// Abstraction over platform telemetry (`os_proc_available_memory`, `task_vm_info`,
/// `DispatchSourceMemoryPressure`, `ProcessInfo.thermalState`, and background notifications).
public protocol SystemTelemetryProvider: Sendable {
    /// Captures a fresh synchronous/async snapshot of current device telemetry.
    func currentSnapshot() async -> SystemTelemetrySnapshot

    /// Stream of asynchronous OS signals (memory warnings, pressure events, thermal, background).
    func eventStream() -> AsyncStream<TelemetryEvent>
}
