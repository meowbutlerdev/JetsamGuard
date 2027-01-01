import Foundation
import JetsamGuardCore

#if canImport(MetricKit) && (os(iOS) || os(macOS))
import MetricKit
#endif

/// Lightweight, JSON-serializable snapshot of the last known survivability state persisted before
/// a potential Jetsam termination or crash.
public struct PreCrashSurvivabilitySnapshot: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let capturedAt: Date
    public let pressureLevel: PressureLevel
    public let thermalLevel: ThermalLevel
    public let isInBackground: Bool
    public let residentModelIDs: [String]
    public let totalResidentModelBytes: UInt64
    public let activeInferenceCount: Int
    public let availableHeadroomBytes: UInt64?
    public let memoryFootprintBytes: UInt64?
    public let processMemoryLimitBytes: UInt64?
    public let lastEventSummary: String?

    public init(
        schemaVersion: Int = 1,
        capturedAt: Date = Date(),
        pressureLevel: PressureLevel,
        thermalLevel: ThermalLevel,
        isInBackground: Bool,
        residentModelIDs: [String],
        totalResidentModelBytes: UInt64,
        activeInferenceCount: Int,
        availableHeadroomBytes: UInt64? = nil,
        memoryFootprintBytes: UInt64? = nil,
        processMemoryLimitBytes: UInt64? = nil,
        lastEventSummary: String? = nil
    ) {
        self.schemaVersion = max(1, schemaVersion)
        self.capturedAt = capturedAt
        self.pressureLevel = pressureLevel
        self.thermalLevel = thermalLevel
        self.isInBackground = isInBackground
        self.residentModelIDs = residentModelIDs
        self.totalResidentModelBytes = totalResidentModelBytes
        self.activeInferenceCount = max(0, activeInferenceCount)
        self.availableHeadroomBytes = availableHeadroomBytes
        self.memoryFootprintBytes = memoryFootprintBytes
        self.processMemoryLimitBytes = processMemoryLimitBytes
        self.lastEventSummary = lastEventSummary
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let capturedAt = try container.decode(Date.self, forKey: .capturedAt)
        let pressureLevel = try container.decode(PressureLevel.self, forKey: .pressureLevel)
        let thermalLevel = try container.decode(ThermalLevel.self, forKey: .thermalLevel)
        let isInBackground = try container.decode(Bool.self, forKey: .isInBackground)
        let residentModelIDs = try container.decode([String].self, forKey: .residentModelIDs)
        let totalResidentModelBytes = try container.decode(UInt64.self, forKey: .totalResidentModelBytes)
        let activeInferenceCount = try container.decode(Int.self, forKey: .activeInferenceCount)
        let availableHeadroomBytes = try container.decodeIfPresent(UInt64.self, forKey: .availableHeadroomBytes)
        let memoryFootprintBytes = try container.decodeIfPresent(UInt64.self, forKey: .memoryFootprintBytes)
        let processMemoryLimitBytes = try container.decodeIfPresent(UInt64.self, forKey: .processMemoryLimitBytes)
        let lastEventSummary = try container.decodeIfPresent(String.self, forKey: .lastEventSummary)

        self.init(
            schemaVersion: schemaVersion,
            capturedAt: capturedAt,
            pressureLevel: pressureLevel,
            thermalLevel: thermalLevel,
            isInBackground: isInBackground,
            residentModelIDs: residentModelIDs,
            totalResidentModelBytes: totalResidentModelBytes,
            activeInferenceCount: activeInferenceCount,
            availableHeadroomBytes: availableHeadroomBytes,
            memoryFootprintBytes: memoryFootprintBytes,
            processMemoryLimitBytes: processMemoryLimitBytes,
            lastEventSummary: lastEventSummary
        )
    }

    public func encodedJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return try encoder.encode(self)
    }

    public static func decodedJSON(from data: Data) throws -> PreCrashSurvivabilitySnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PreCrashSurvivabilitySnapshot.self, from: data)
    }
}

/// Atomic on-disk persistence store for ``PreCrashSurvivabilitySnapshot`` records.
///
/// Attach `CrashSnapshotStore` to a `ResourceWatchdog` so high-signal pressure, residency, thermal,
/// and early-stop transitions are atomically flushed to disk for post-mortem Jetsam correlation
/// on the next app launch.
public actor CrashSnapshotStore {
    public let fileURL: URL
    public let previousSessionFileURL: URL
    private var hasRotatedForCurrentSession = false

    public init(
        fileURL: URL = CrashSnapshotStore.defaultFileURL(),
        previousSessionFileURL: URL? = nil
    ) {
        self.fileURL = fileURL
        self.previousSessionFileURL = previousSessionFileURL
            ?? Self.defaultPreviousSessionFileURL(for: fileURL)
    }

    /// Default snapshot location inside the app's caches directory (`JetsamGuard/last_survivability_snapshot.json`).
    public static func defaultFileURL() -> URL {
        let baseDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return baseDirectory
            .appendingPathComponent("JetsamGuard", isDirectory: true)
            .appendingPathComponent("last_survivability_snapshot.json", isDirectory: false)
    }

    /// Derives the sibling archive URL used to preserve the previous session's last snapshot across relaunches.
    public static func defaultPreviousSessionFileURL(for currentFileURL: URL) -> URL {
        currentFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("previous_survivability_snapshot.json", isDirectory: false)
    }

    /// Archives any pre-existing snapshot at `fileURL` into `previousSessionFileURL` at most once per store instance
    /// so new-session writes never destroy the prior session's post-mortem Jetsam snapshot.
    public func archivePreviousSessionIfNeeded() throws {
        guard !hasRotatedForCurrentSession else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            hasRotatedForCurrentSession = true
            return
        }
        let directory = previousSessionFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousData = try Data(contentsOf: fileURL)
        try previousData.write(to: previousSessionFileURL, options: [.atomic])
        hasRotatedForCurrentSession = true
    }

    /// Atomically writes `snapshot` to disk as ISO-8601 JSON, preserving any prior session snapshot first.
    public func save(_ snapshot: PreCrashSurvivabilitySnapshot) throws {
        try archivePreviousSessionIfNeeded()
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try snapshot.encodedJSON(prettyPrinted: false)
        try data.write(to: fileURL, options: [.atomic])
    }

    /// Loads the current session's persisted snapshot if present, or returns `nil` if no file exists.
    public func load() throws -> PreCrashSurvivabilitySnapshot? {
        try loadSnapshot(at: fileURL)
    }

    /// Loads the archived previous-session snapshot if present, or returns `nil` if none was archived.
    public func loadPreviousSession() throws -> PreCrashSurvivabilitySnapshot? {
        try loadSnapshot(at: previousSessionFileURL)
    }

    /// Removes the current session snapshot file if present.
    public func clear() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Removes the archived previous-session snapshot file if present.
    public func clearPreviousSession() throws {
        guard FileManager.default.fileExists(atPath: previousSessionFileURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: previousSessionFileURL)
    }

    private func loadSnapshot(at url: URL) throws -> PreCrashSurvivabilitySnapshot? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        return try PreCrashSurvivabilitySnapshot.decodedJSON(from: data)
    }

    /// Captures the live state of `watchdog` atomically in a single actor turn and persists it to `fileURL`.
    @discardableResult
    public func capture(
        from watchdog: ResourceWatchdog,
        lastEvent: JetsamGuardEvent? = nil,
        at now: Date = Date()
    ) async throws -> PreCrashSurvivabilitySnapshot {
        let state = await watchdog.runtimeStateSnapshot()
        let telemetry = state.lastTelemetrySnapshot

        let snapshot = PreCrashSurvivabilitySnapshot(
            capturedAt: now,
            pressureLevel: state.pressureLevel,
            thermalLevel: state.thermalLevel,
            isInBackground: state.isInBackground,
            residentModelIDs: state.residentModelIDs,
            totalResidentModelBytes: state.totalResidentModelBytes,
            activeInferenceCount: state.activeInferenceCount,
            availableHeadroomBytes: telemetry?.availableHeadroomBytes,
            memoryFootprintBytes: telemetry?.memoryFootprintBytes,
            processMemoryLimitBytes: telemetry?.processMemoryLimitBytes,
            lastEventSummary: lastEvent.map { OSLogEventSink.formatMessage(for: $0) }
        )
        try save(snapshot)
        return snapshot
    }

    /// Starts a background task that archives any prior-session snapshot and persists updated snapshots
    /// whenever high-signal survivability events occur on `watchdog.events`. Cancel the returned `Task` to detach.
    @discardableResult
    public nonisolated func attach(
        to watchdog: ResourceWatchdog,
        minimumPressureLevel: PressureLevel = .elevated
    ) -> Task<Void, Never> {
        let stream = watchdog.events
        return Task { [self] in
            try? await self.archivePreviousSessionIfNeeded()
            _ = try? await self.capture(from: watchdog)
            for await event in stream {
                if Task.isCancelled { break }
                guard Self.shouldPersist(event: event, minimumPressureLevel: minimumPressureLevel) else {
                    continue
                }
                _ = try? await self.capture(from: watchdog, lastEvent: event)
            }
        }
    }

    internal static func shouldPersist(
        event: JetsamGuardEvent,
        minimumPressureLevel: PressureLevel
    ) -> Bool {
        switch event.kind {
        case let .pressureChanged(_, to, _, _):
            return to >= minimumPressureLevel
        case .modelRegistered,
             .modelFootprintReconciled,
             .modelEvicted,
             .modelEvictionDeferred,
             .leaseStopRequested,
             .admissionRejected,
             .thermalThrottlingEngaged,
             .backgroundCleanupExecuted,
             .fallbackTriggered:
            return true
        case .cacheLimitAdjusted,
             .cacheCleared,
             .thermalRecovered,
             .idleModelUnloaded,
             .routeRecommended:
            return false
        }
    }
}

/// Platform-independent diagnostic summary correlating a MetricKit memory or crash payload
/// with the last persisted ``PreCrashSurvivabilitySnapshot``.
public struct MetricKitDiagnosticReport: Sendable, Codable, Equatable {
    public let receivedAt: Date
    public let payloadBeginDate: Date?
    public let payloadEndDate: Date?
    public let peakMemoryUsageBytes: UInt64?
    public let averageSuspendedMemoryBytes: UInt64?
    public let crashDiagnosticCount: Int
    public let crashSignalDescriptions: [String]
    public let correlatedSnapshot: PreCrashSurvivabilitySnapshot?

    public init(
        receivedAt: Date = Date(),
        payloadBeginDate: Date? = nil,
        payloadEndDate: Date? = nil,
        peakMemoryUsageBytes: UInt64? = nil,
        averageSuspendedMemoryBytes: UInt64? = nil,
        crashDiagnosticCount: Int = 0,
        crashSignalDescriptions: [String] = [],
        correlatedSnapshot: PreCrashSurvivabilitySnapshot? = nil
    ) {
        self.receivedAt = receivedAt
        self.payloadBeginDate = payloadBeginDate
        self.payloadEndDate = payloadEndDate
        self.peakMemoryUsageBytes = peakMemoryUsageBytes
        self.averageSuspendedMemoryBytes = averageSuspendedMemoryBytes
        self.crashDiagnosticCount = max(0, crashDiagnosticCount)
        self.crashSignalDescriptions = crashSignalDescriptions
        self.correlatedSnapshot = correlatedSnapshot
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let receivedAt = try container.decode(Date.self, forKey: .receivedAt)
        let payloadBeginDate = try container.decodeIfPresent(Date.self, forKey: .payloadBeginDate)
        let payloadEndDate = try container.decodeIfPresent(Date.self, forKey: .payloadEndDate)
        let peakMemoryUsageBytes = try container.decodeIfPresent(UInt64.self, forKey: .peakMemoryUsageBytes)
        let averageSuspendedMemoryBytes = try container.decodeIfPresent(UInt64.self, forKey: .averageSuspendedMemoryBytes)
        let crashDiagnosticCount = try container.decode(Int.self, forKey: .crashDiagnosticCount)
        let crashSignalDescriptions = try container.decode([String].self, forKey: .crashSignalDescriptions)
        let correlatedSnapshot = try container.decodeIfPresent(
            PreCrashSurvivabilitySnapshot.self,
            forKey: .correlatedSnapshot
        )

        self.init(
            receivedAt: receivedAt,
            payloadBeginDate: payloadBeginDate,
            payloadEndDate: payloadEndDate,
            peakMemoryUsageBytes: peakMemoryUsageBytes,
            averageSuspendedMemoryBytes: averageSuspendedMemoryBytes,
            crashDiagnosticCount: crashDiagnosticCount,
            crashSignalDescriptions: crashSignalDescriptions,
            correlatedSnapshot: correlatedSnapshot
        )
    }
}

/// Bridges Apple `MetricKit` (`MXMetricManager`) memory and crash diagnostics with
/// ``CrashSnapshotStore`` so production Jetsam kills and peak memory spikes can be correlated
/// with the last persisted ``PreCrashSurvivabilitySnapshot``.
public final class MetricKitSurvivabilitySubscriber: NSObject, @unchecked Sendable {
    private let store: CrashSnapshotStore
    private let onReport: @Sendable (MetricKitDiagnosticReport) async -> Void
    private let lock = NSLock()
    private var isSubscribed = false

    public init(
        store: CrashSnapshotStore = CrashSnapshotStore(),
        onReport: @escaping @Sendable (MetricKitDiagnosticReport) async -> Void
    ) {
        self.store = store
        self.onReport = onReport
        super.init()
    }

    deinit {
        stop()
    }

    /// Registers this subscriber with `MXMetricManager.shared` on supported Apple platforms.
    public func start() {
        #if canImport(MetricKit) && (os(iOS) || os(macOS))
        lock.withLock {
            guard !isSubscribed else { return }
            MXMetricManager.shared.add(self)
            isSubscribed = true
        }
        #endif
    }

    /// Unregisters this subscriber from `MXMetricManager.shared`.
    public func stop() {
        #if canImport(MetricKit) && (os(iOS) || os(macOS))
        lock.withLock {
            guard isSubscribed else { return }
            MXMetricManager.shared.remove(self)
            isSubscribed = false
        }
        #endif
    }

    /// Builds a ``MetricKitDiagnosticReport`` correlated with the previous session's archived snapshot
    /// (falling back to the current session snapshot if none was archived) and forwards it to `onReport`.
    @discardableResult
    public func deliverCorrelatedReport(
        payloadBeginDate: Date? = nil,
        payloadEndDate: Date? = nil,
        peakMemoryUsageBytes: UInt64? = nil,
        averageSuspendedMemoryBytes: UInt64? = nil,
        crashDiagnosticCount: Int = 0,
        crashSignalDescriptions: [String] = [],
        receivedAt: Date = Date()
    ) async -> MetricKitDiagnosticReport {
        try? await store.archivePreviousSessionIfNeeded()
        let previousSnapshot = try? await store.loadPreviousSession()
        let snapshot: PreCrashSurvivabilitySnapshot?
        if let previousSnapshot {
            snapshot = previousSnapshot
        } else {
            snapshot = try? await store.load()
        }
        let report = MetricKitDiagnosticReport(
            receivedAt: receivedAt,
            payloadBeginDate: payloadBeginDate,
            payloadEndDate: payloadEndDate,
            peakMemoryUsageBytes: peakMemoryUsageBytes,
            averageSuspendedMemoryBytes: averageSuspendedMemoryBytes,
            crashDiagnosticCount: crashDiagnosticCount,
            crashSignalDescriptions: crashSignalDescriptions,
            correlatedSnapshot: snapshot
        )
        await onReport(report)
        return report
    }

    internal static func clampedBytes(from measurement: Measurement<UnitInformationStorage>) -> UInt64 {
        let bytes = measurement.converted(to: .bytes).value
        guard bytes.isFinite, bytes > 0 else { return 0 }
        if bytes >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(bytes)
    }
}

#if canImport(MetricKit) && (os(iOS) || os(macOS))
extension MetricKitSurvivabilitySubscriber: MXMetricManagerSubscriber {
    #if os(iOS)
    public func didReceive(_ payloads: [MXMetricPayload]) {
        let extracted = payloads.map { payload -> (Date, Date, UInt64?, UInt64?) in
            let peakBytes = payload.memoryMetrics.map {
                Self.clampedBytes(from: $0.peakMemoryUsage)
            }
            let avgSuspendedBytes = payload.memoryMetrics.map {
                Self.clampedBytes(from: $0.averageSuspendedMemory.averageMeasurement)
            }
            return (payload.timeStampBegin, payload.timeStampEnd, peakBytes, avgSuspendedBytes)
        }

        Task { [self] in
            for item in extracted {
                _ = await self.deliverCorrelatedReport(
                    payloadBeginDate: item.0,
                    payloadEndDate: item.1,
                    peakMemoryUsageBytes: item.2,
                    averageSuspendedMemoryBytes: item.3
                )
            }
        }
    }
    #endif

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let extracted = payloads.map { payload -> (Date, Date, Int, [String]) in
            let crashes = payload.crashDiagnostics ?? []
            let descriptions = crashes.map { crash -> String in
                var parts: [String] = []
                if let signal = crash.signal?.intValue {
                    parts.append("signal=\(signal)")
                }
                if let exceptionType = crash.exceptionType?.intValue {
                    parts.append("exceptionType=\(exceptionType)")
                }
                if let exceptionCode = crash.exceptionCode?.intValue {
                    parts.append("exceptionCode=\(exceptionCode)")
                }
                if let reason = crash.terminationReason, !reason.isEmpty {
                    parts.append("reason=\(reason)")
                }
                return parts.isEmpty ? "crash_diagnostic" : parts.joined(separator: " ")
            }
            return (payload.timeStampBegin, payload.timeStampEnd, crashes.count, descriptions)
        }

        Task { [self] in
            for item in extracted {
                _ = await self.deliverCorrelatedReport(
                    payloadBeginDate: item.0,
                    payloadEndDate: item.1,
                    crashDiagnosticCount: item.2,
                    crashSignalDescriptions: item.3
                )
            }
        }
    }
}
#endif
