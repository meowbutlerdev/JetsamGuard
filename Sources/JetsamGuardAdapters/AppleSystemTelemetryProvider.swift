import Foundation
import JetsamGuardCore

#if canImport(Darwin)
import Darwin
#endif

#if canImport(Dispatch)
import Dispatch
#endif

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Production Apple-platform telemetry provider wiring real OS memory, Jetsam headroom,
/// `DispatchSourceMemoryPressure`, `ProcessInfo.thermalState`, and lifecycle notifications.
public final class AppleSystemTelemetryProvider: SystemTelemetryProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<TelemetryEvent>.Continuation] = [:]
    private var currentOSPressure: OSMemoryPressureSignal = .normal
    private var isInBackground: Bool = false

    #if canImport(Dispatch)
    private let pressureQueue = DispatchQueue(label: "com.jetsamguard.memory-pressure", qos: .utility)
    private var pressureSource: DispatchSourceMemoryPressure?
    #endif

    private var notificationTokens: [NSObjectProtocol] = []

    public init() {
        setupMemoryPressureSource()
        setupNotifications()
    }

    deinit {
        #if canImport(Dispatch)
        pressureSource?.cancel()
        #endif

        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        #if canImport(AppKit) && !canImport(UIKit)
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in notificationTokens {
            wsCenter.removeObserver(token)
        }
        #endif

        lock.lock()
        let active = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in active {
            continuation.finish()
        }
    }

    public func currentSnapshot() async -> SystemTelemetrySnapshot {
        let physical = ProcessInfo.processInfo.physicalMemory
        let footprint = Self.readProcessPhysicalFootprintBytes()
        let available = Self.readAvailableHeadroomBytes(
            physicalMemoryBytes: physical,
            footprintBytes: footprint
        )
        let thermal = Self.mapThermalState(ProcessInfo.processInfo.thermalState)

        let (osSignal, background): (OSMemoryPressureSignal, Bool) = lock.withLock {
            (currentOSPressure, isInBackground)
        }

        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        let processLimit: UInt64? = available > 0 ? (available &+ footprint) : nil
        #else
        let processLimit: UInt64? = nil
        #endif

        return SystemTelemetrySnapshot(
            timestamp: Date(),
            physicalMemoryBytes: physical,
            availableHeadroomBytes: available,
            memoryFootprintBytes: footprint,
            processMemoryLimitBytes: processLimit,
            osPressureSignal: osSignal,
            thermalLevel: thermal,
            isInBackground: background
        )
    }

    public func eventStream() -> AsyncStream<TelemetryEvent> {
        let id = UUID()
        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            self.lock.lock()
            self.continuations[id] = continuation
            self.lock.unlock()

            continuation.onTermination = { @Sendable [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    // MARK: - Low-Level Darwin / Mach Telemetry

    /// Reads the process's real `phys_footprint` via `task_info(TASK_VM_INFO)` — the exact metric Jetsam tracks.
    public static func readProcessPhysicalFootprintBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if result == KERN_SUCCESS {
            return UInt64(info.phys_footprint)
        }
        return 0
        #else
        return 0
        #endif
    }

    /// Reads remaining Jetsam headroom on iOS (`os_proc_available_memory()`) or estimates available
    /// unified memory headroom on macOS using `host_statistics64` / `phys_footprint`.
    public static func readAvailableHeadroomBytes(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        footprintBytes: UInt64? = nil
    ) -> UInt64 {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        let available = UInt64(os_proc_available_memory())
        if available > 0 {
            return available
        }
        let used = footprintBytes ?? readProcessPhysicalFootprintBytes()
        return physicalMemoryBytes > used ? (physicalMemoryBytes - used) : 0
        #elseif os(macOS)
        if let vmAvailable = readMacOSAvailableMemoryBytes() {
            return min(physicalMemoryBytes, vmAvailable)
        }
        let used = footprintBytes ?? readProcessPhysicalFootprintBytes()
        return physicalMemoryBytes > used ? (physicalMemoryBytes - used) : 0
        #else
        let used = footprintBytes ?? 0
        return physicalMemoryBytes > used ? (physicalMemoryBytes - used) : 0
        #endif
    }

    #if os(macOS)
    private static func readMacOSAvailableMemoryBytes() -> UInt64? {
        var pageSize: vm_size_t = 0
        let hostPort = mach_host_self()
        guard host_page_size(hostPort, &pageSize) == KERN_SUCCESS else {
            return nil
        }

        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr: kern_return_t = withUnsafeMutablePointer(to: &vmStats) { statsPtr in
            statsPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        // Available headroom on macOS = free + inactive + purgeable + speculative pages.
        let availablePages = UInt64(vmStats.free_count)
            &+ UInt64(vmStats.inactive_count)
            &+ UInt64(vmStats.purgeable_count)
            &+ UInt64(vmStats.speculative_count)
        return availablePages &* UInt64(pageSize)
    }
    #endif

    public static func mapThermalState(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal:
            return .nominal
        case .fair:
            return .fair
        case .serious:
            return .serious
        case .critical:
            return .critical
        @unknown default:
            return .fair
        }
    }

    // MARK: - OS Signal Setup

    private func setupMemoryPressureSource() {
        #if canImport(Dispatch)
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: pressureQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let signal: OSMemoryPressureSignal
            if event.contains(.critical) {
                signal = .critical
            } else if event.contains(.warning) {
                signal = .warning
            } else {
                signal = .normal
            }
            self.lock.lock()
            self.currentOSPressure = signal
            self.lock.unlock()
            self.broadcast(.memoryPressure(signal, timestamp: Date()))
        }
        source.resume()
        self.pressureSource = source
        #endif
    }

    private func setupNotifications() {
        let center = NotificationCenter.default

        let thermalToken = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let level = Self.mapThermalState(ProcessInfo.processInfo.thermalState)
            self.broadcast(.thermalStateChanged(level, timestamp: Date()))
        }
        notificationTokens.append(thermalToken)

        #if canImport(UIKit)
        let memWarningToken = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // Emit transient memory warning without permanently latching `currentOSPressure = .critical`,
            // because iOS does not post a corresponding "all clear" notification.
            self.broadcast(.memoryWarning(timestamp: Date()))
        }
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.isInBackground = true
            self.lock.unlock()
            self.broadcast(.didEnterBackground(timestamp: Date()))
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.isInBackground = false
            self.lock.unlock()
            self.broadcast(.willEnterForeground(timestamp: Date()))
        }
        notificationTokens.append(contentsOf: [memWarningToken, bgToken, fgToken])
        #elseif canImport(AppKit)
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepToken = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.isInBackground = true
            self.lock.unlock()
            self.broadcast(.didEnterBackground(timestamp: Date()))
        }
        let wakeToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.isInBackground = false
            self.lock.unlock()
            self.broadcast(.willEnterForeground(timestamp: Date()))
        }
        notificationTokens.append(contentsOf: [sleepToken, wakeToken])
        #endif
    }

    private func broadcast(_ event: TelemetryEvent) {
        lock.lock()
        let active = Array(continuations.values)
        lock.unlock()
        for continuation in active {
            continuation.yield(event)
        }
    }
}

public extension JetsamGuardPolicy {
    /// Returns a recommended policy automatically calibrated to the current Apple device's
    /// platform class and physical RAM (`ProcessInfo.processInfo.physicalMemory`).
    static func recommendedForCurrentDevice() -> JetsamGuardPolicy {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        let platform: DevicePlatformClass = .iOS
        #elseif os(macOS)
        let platform: DevicePlatformClass = .macOS
        #else
        let platform: DevicePlatformClass = .custom
        #endif
        return JetsamGuardPolicy.recommended(
            for: platform,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
    }
}
